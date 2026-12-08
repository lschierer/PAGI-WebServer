package LinkCheck::Role::Parser;
use v5.42;
use utf8::all;
# cspell: disable

use Mooish::Base -role;

use LinkCheck::Util qw(normalize_url_string);

use Mojo::DOM58;
use URI;
use Scalar::Util   qw(blessed);
use HTML::Entities qw(decode_entities);

# Link sources, in the order they are reported. Each is [ matcher, attribute ].
# A matcher is [ \%tags, \@required_attrs, $needs_svg_ancestor ]: an element
# matches when its tag is one of %tags, it has ANY of the required attributes
# and, where flagged, it sits inside an <svg>. This is what the CSS selectors
#   a[href], area[href] | img[src], iframe[src], script[src], source[src]
#   link[href] | object[data] | svg (a|use|image)[href] / [xlink:href]
# used to express; one tree walk replaces a dozen selector passes over the page.
our @LINK_SOURCES = (
  [[{ a => 1, area => 1 },                               ['href'], 0], 'href'],
  [[{ img => 1, iframe => 1, script => 1, source => 1 }, ['src'],  0], 'src'],
  [[{ link => 1 },                                       ['href'], 0], 'href'],
  [[{ object => 1 },                                     ['data'], 0], 'data'],
  [[{ a => 1 },     ['href', 'xlink:href'],                        1], 'href'],
  [[{ use => 1 },   ['href', 'xlink:href'],                        1], 'href'],
  [[{ image => 1 }, ['href', 'xlink:href'],                        1], 'href'],
);

# HINT (big picture): parsing is the CPU-bound part (~260 ms/page). A Future
# does NOT help with CPU work: while the parent is inside parse_one it is not
# serving the loop, so every in-flight fetch stalls. That is the one reason to
# use child processes in this program.
#
# parse_one is already the ideal shape for that: a "pure" function. Everything
# it needs arrives in $item, and everything it produces is its return value;
# it touches no shared state. IO::Async::Function's docs ask for exactly this.
# Two ways to run it, pick one to learn:
#  (a) IO::Async::Function with max_workers => N. A pool of forked workers that
#      you $loop->add once. `->call(args => [...])` returns a Future that is done
#      with the return value. Arguments and results are serialised through a
#      pipe, so they must be plain data (strings, hashes, arrays), not objects
#      like URI. This is the closest match to what parse_task did.
#  (b) $loop->spawn_child (or IO::Async::Process). These start a process per
#      call and the parent only learns the exit code through on_exit. That is
#      the right tool for "run a command and see if it worked", but a result
#      has to travel some other way. That is where Hash::SharedMem fits: the
#      child writes its result under the URL key and exits, and the parent's
#      on_exit callback completes a Future, then reads the key. Wrap the
#      callback in a Future yourself with $loop->new_future ... ->done(...).
#      Costs to be aware of: one fork per page (~1300), and you must limit how
#      many run at once or you will fork all of them together.
# Either way the worker is a fork, so it inherits whatever the parent holds at
# that moment (open sockets, the UA, the loop). Create the workers early, before
# the first fetch, and never run the parent's loop inside the child.
#
# WRONG (now): parse_task below is the MCE step. It depends on MCE->gather and on
# LinkCheck::Worker, which has been deleted. Nothing can call it. What it did,
# in plain terms: for each item, call parse_one on a long-lived object, return
# the list. In the new design the "long-lived object" is built once per worker
# in Function's init_code (or per child), and the loop over items disappears,
# because you make one call per page.
#
# NOTE: parse_task is a Step task sub, not a method.
# It must instantiate something that has parse_one + logger.

sub parse_task ($mce, $chunk_ref, $chunk_id) {
  state $worker_obj = LinkCheck::Worker->new();

  my @results;
  for my $item (@$chunk_ref) {
    push @results, $worker_obj->parse_one($item);
  }

  MCE->gather(\@results);
}

sub parse_one ($self, $item) {
  # Carry through fetch metadata
  my $url          = $item->{url};
  my $content_type = $item->{content_type} // '';
  my $body         = $item->{body};

  my $out = {
    url          => $url,
    ok           => $item->{ok}          // 0,
    http_status  => $item->{http_status} // 0,
    error        => $item->{error},
    content_type => $content_type,

    discovered_internal => [],
    discovered_external => [],
    anchors             => [],
    anchor_refs         => [],
  };

  # If fetch already failed, parsing yields nothing new
  return $out unless $out->{ok};

  # Non-HTML => nothing to parse
  if ($content_type && $content_type !~ m{text/html}i) {
    delete $out->{body};
    return $out;
  }

  unless (defined($body) && length($body)) {
    $out->{error} = ($out->{error} // '') . ' (missing body)';
    return $out;
  }

  # Links resolve against where the page actually came from, which differs from
  # $url after a redirect (see Fetcher::get_handler). $url stays the page's
  # identity for reporting and for its own anchors.
  my $base_url  = $item->{final_url} // $url;
  my $page_uri  = URI->new($url);
  my $base_host = lc($page_uri->host // '');

  $self->logger->debug(sprintf('parsing page "%s"', $page_uri));

  my (@internal, @external, @anchor_refs, @anchors);

  # _classify_and_record is a pure function of the raw attribute value for a
  # given page, and the same URL is typically referenced many times on a page
  # (nav, footer, repeated links). Classify each distinct value once.
  my %seen_raw;
  my $record = sub ($raw) {
    return if $seen_raw{$raw}++;
    _classify_and_record($self, $url, $base_url, $raw, $base_host, \@internal,
      \@external, \@anchor_refs);
  };

  my $dom;
  eval { $dom = Mojo::DOM58->new($body); 1 } or $dom = undef;

  if ($dom) {
    my ($ids, $names, $matched) = _walk_dom($dom->tree);
    push @anchors, @$ids, @$names;

    # Same order as before: per link source, first its own attribute on every
    # matching element, then xlink:href on every matching element.
    for my $i (0 .. $#LINK_SOURCES) {
      my $attr  = $LINK_SOURCES[$i][1];
      my $elems = $matched->[$i];
      for my $attrs (@$elems) {
        my $raw = $attrs->{$attr};
        $record->($raw) if defined $raw && length $raw;
      }
      for my $attrs (@$elems) {
        my $raw = $attrs->{'xlink:href'};
        $record->($raw) if defined $raw && length $raw;
      }
    }
  }

  # Regex fallback — decode HTML entities so that e.g. &#39; doesn't get
  # misinterpreted as a URI fragment separator by URI->new.
  for my $raw (_scan_html_for_urls($body)) {
    $record->(decode_entities($raw));
  }

  # Dedupe
  my %seen_i;
  @internal = grep { defined && length && !$seen_i{$_}++ } @internal;
  my %seen_e;
  @external = grep { defined && length && !$seen_e{$_}++ } @external;

  my %seen_a;
  @anchors = grep { defined && length && !$seen_a{$_}++ } @anchors;

  my %seen_ar;
  @anchor_refs = grep {
    my $k = ($_->{url} // '') . ($_->{anchor} // '');
    $k && !$seen_ar{$k}++;
  } @anchor_refs;

  $out->{discovered_internal} = \@internal;
  $out->{discovered_external} = \@external;
  $out->{anchors}             = \@anchors;
  $out->{anchor_refs}         = \@anchor_refs;

  return $out;
}

# One pass over the DOM tree (Mojo::DOM58 layout: ['root', @kids] and
# ['tag', $name, \%attrs, $parent, @kids]). Returns the [id] values, the
# a[name] values, and for each @LINK_SOURCES entry the attribute hashes of the
# elements matching it, all in document order.
sub _walk_dom ($tree) {
  my (@ids, @names, @matched);
  push @matched, [] for @LINK_SOURCES;

  my @stack = ([$tree, 0]);
  while (my $entry = pop @stack) {
    my ($node, $in_svg) = @$entry;
    my $type = $node->[0];

    if ($type eq 'tag') {
      my ($name, $attrs) = @$node[1, 2];
      $attrs //= {};

      if (exists $attrs->{id}) {
        my $id = $attrs->{id};
        push @ids, $id if defined $id && length $id;
      }
      if ($name eq 'a' && exists $attrs->{name}) {
        my $n = $attrs->{name};
        push @names, $n if defined $n && length $n;
      }

      for my $i (0 .. $#LINK_SOURCES) {
        my ($tags, $need, $svg) = @{ $LINK_SOURCES[$i][0] };
        next unless $tags->{$name};
        next if $svg && !$in_svg;
        next unless grep { exists $attrs->{$_} } @$need;
        push @{ $matched[$i] }, $attrs;
      }

      my $child_svg = $in_svg || $name eq 'svg' ? 1 : 0;
      push @stack, map { [$_, $child_svg] } reverse @$node[4 .. $#$node];
    }
    elsif ($type eq 'root') {
      push @stack, map { [$_, 0] } reverse @$node[1 .. $#$node];
    }
  }

  return (\@ids, \@names, \@matched);
}

# The attributes the DOM pass may have missed (markup it could not parse). Not the contents of <script> and <style>:
# they are code, not markup, and code like `let data = JSON.parse($('x'))` reads as an attribute to the pattern below,
# which then reports "JSON.parse($(" as a link. Their opening tags are kept, so a <script src=...> is still seen.
sub _scan_html_for_urls ($html) {
  $html =~ s{(<(script|style)\b[^>]*>).*?(</\2\s*>)}{$1$3}gis;
  my @out;
  while (
    $html =~ m{
    \b(?:href|src|data)\s*=\s*
    (?:
      "([^"]+)" |
      '([^']+)' |
      ([^\s"'<>]+)
    )
  }igx
  ) {
    push @out, (defined $1 ? $1 : defined $2 ? $2 : $3);
  }
  return @out;
}

sub _classify_and_record ($self, $page_url, $base_url, $raw, $base_host,
  $internal_ref, $external_ref, $anchor_refs_ref) {
  return if $raw =~ m{^(?:mailto:|tel:|javascript:|data:)}i;

  # Pure same-page fragment
  if ($raw =~ /^#(.+)/) {
    my $a = $1;
    $a =~ s/^#//;
    push @$anchor_refs_ref, { url => $page_url, anchor => "#$a" };
    return;
  }

  my $abs;
  eval { $abs = URI->new_abs($raw, $base_url); 1 } or return;

  my $frag = $abs->fragment;
  $abs->fragment(undef);

  my $canon = normalize_url_string($abs);

  my $host = lc($abs->host // '');

  if (defined $frag && length $frag && $host eq $base_host) {
    my $frag_norm = $frag;
    $frag_norm =~ s/^#//;
    push @$anchor_refs_ref, { url => $canon, anchor => "#$frag_norm" };
  }

  if ($host eq $base_host) {
    push @$internal_ref, $canon;
  }
  else {
    push @$external_ref, $canon;
  }
}

1;
__END__
