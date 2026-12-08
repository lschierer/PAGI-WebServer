package LinkCheck::App;
# =============================================================================
# ROADMAP: from the MCE version (commit b8479fb) to Futures + IO::Async
#
# Was:  while (pages to do) { MCE forks 8 workers; fetch a "wave"; parse it;
#       collect results; compute next wave }.  Validate at the end.
#
# Now the work splits by WHAT KIND OF WAITING it is:
#   fetch    waits on the network -> one process, one IO::Async::Loop, many
#            requests in flight at once, each a Future (Fetcher.pm). No child.
#   parse    burns CPU            -> child processes (Parser.pm), called from the
#            loop, each call returns a Future.
#   state    ONE source of truth: the Hash::SharedMem hash holds every URL's
#            status, body and result (see State.pm for the states, the
#            transition table and the stale-state recovery). The parent keeps only
#            Futures and rebuildable caches. Children read their input from
#            it and write their output to it.
#   validate lookups in the hash   -> in the parent, once targets have settled.
#
# Questions to answer for yourself, in this order:
#  1. What is the life of ONE page as a chain of Futures?
#       fetch_one($url)  ->then  parse (child)  ->then  record result and
#       queue newly found links.   Write that chain on paper first.
#  2. Do you still need waves? A wave is a barrier ("wait until all 50 are done
#     before starting any new ones") that MCE imposed. With Futures, a page that
#     finishes can start its newly found links immediately. You need (a) a queue
#     of URLs not started yet, (b) a count of requests in flight, (c) a limit on
#     (b) (--workers), and (d) a stopping rule: queue empty AND nothing in
#     flight. Look at Future::Utils fmap_void/repeat, or a hand-written
#     "start another when one finishes" function.
#  3. When you start many Futures at once, which combinator do you want?
#     Future->wait_all (wait for every one, never fails), needs_all (fails fast
#     on the first failure), wait_any/needs_any (first wins, the rest are
#     cancelled). Which one fits "one bad page must not stop the crawl"?
#  4. How does the program finally block? There should be exactly ONE place
#     that runs the loop until the top-level Future is done. If you find
#     yourself calling loop_once inside a method, something is wrong.
#  4b. Futures signal, the hash stores. Never poll the hash to find out
#     whether a child finished: the parent learns that from the Future (the
#     Function call, or spawn_child's on_exit). The child writes its result to the
#     hash BEFORE it returns, so by the time the Future is done the result is
#     already readable.
#  4c. Every step is "move from state A to B" through the one transition helper.
#     Before dispatching work, the helper's compare-and-set is what stops a URL
#     being fetched or parsed twice. On failure, send the URL back (see
#     "stale states" in State.pm) rather than leaving it in a working state.
#  4d. Startup: if the hash directory already has content, reset the working
#     states before anything runs.
#  5. Where does the report order come from? Results now arrive in completion
#     order, not wave order. _done already sorts by URL; is that enough to keep
#     the report identical to the golden output?
#
# Pitfalls worth knowing before you start:
#  * Nothing in a Future chain may block (sleep, a blocking read, a long
#    parse). While the parent blocks, no request in flight makes progress.
#  * A Future that nobody holds a reference to may be destroyed before it
#    completes. Keep the ones you start (an array or hash of them) until they are done.
#  * An exception inside a then/catch callback turns into a FAILED Future. If
#    nobody looks at it the error disappears silently. Make sure the top-level
#    Future is checked (->get rethrows the failure).
# =============================================================================
use v5.42;
use utf8::all;
# cspell: disable

use Mooish::Base -standard;
with 'LinkCheck::Role::Logger';
with 'LinkCheck::Role::State';
with 'LinkCheck::Role::Fetcher';
# WRONG (now): Parser and Validator are no longer composed, so parse_one and
# validate_one do not exist on this class. execute needs both. (Each role also
# needs its MCE leftovers removed first, see the comments in those files.)
use LinkCheck::Util qw(canon_uri canon_url_string);

require Path::Tiny;
require List::Util;
require Data::Printer;

use Sereal       qw( encode_sereal decode_sereal );
use Time::HiRes  qw(time sleep);
use Scalar::Util qw(blessed);
use URI;


use Carp;

# HINT: `coerce` expects a coderef (or 1 together with an isa type that defines
# a coercion). A type object like Types::Standard::Int is not a coercion. What
# you want here is probably `isa => Int` (a validation, not a conversion). It
# was `default => 8` in the committed version and that was fine.
has param workers => (
   is      => 'ro',
   coerce  => Types::Standard::Int,
   default => 8,
);
 
# HINT: `InstanceOf(['URI'])` is also not a coercion, and the default is wrong
# in two ways: URI->new('localhost','http') gives a URI with no scheme and no
# host (so `base` below would die on ->host), and the committed default
# was 'http://localhost:300' (port?). bin/check_broken_links now builds a URI
# before calling new, so the default may not matter. The committed version used
# a coerce coderef that accepted a string or a URI; that was the simpler idea.
has param start => (
   is                => 'ro',
   coerce            => Types::Standard::InstanceOf(['URI']),
   default => sub {
     return URI->new('localhost', 'http');
   }
 );

# HINT: unused. With one UA in one process there is nothing to keep a list of.
has field fetchers => (
  is      => 'ro',
  coerce  => Types::Standard::ArrayRef,
  default => sub {
    return [];
  }
);
 
sub base {
   my $self = shift;
   my $u    = $self->start->clone;
   say "start is $u";
   $u->fragment(undef);
   $u->query(undef);
   $u->path('/');
   my $h = {
     host => lc($u->host),
     url  => $u,
   };
   return $h;
}

# entry point
sub execute ($self) {

  unless (defined($self->start) && blessed($self->start)) {
    croak('start must be defined as a URI');
    return;
  }
  $self->logger->notice(sprintf('starting url is "%s"', $self->start));

  # CHANGED: this plain queue plus %seen was right for the first design and is
  # now the wrong place for the truth. Per the decision in State.pm, the shared
  # hash decides whether a URL has been seen, using one atomic step (shash_gset
  # or shash_cset on its state key, see State.pm) instead of `next if $seen{..}++`.
  # An array of URLs to start next is still fine as long as it is a cache you
  # could rebuild from the hash.
  my @pending = ($self->start->as_string);
  my %seen;
  $seen{ $pending[0] } = 1;

  my @all_page_summaries;    # whatever Parser emits per page

  # WRONG: min(workers-1, 1) is always 1 (or less). The committed version meant
  # "workers-1, but at least 1", which is max. Both variables are also unused.
  # In the new design you need one number: how many pages may be in flight.
  my $fetch_workers = List::Util::min($self->workers - 1, 1);
  my $parse_workers = 1;

  my $wave_num = 0;
  # WRONG: this loop never ends. Each pass copies @pending to @wave, empties it,
  # and then refills it with one entry per URL, so @pending is never empty. It
  # also never fetches anything: `$self->loop->later` is called with no
  # callback, and `later` expects a coderef to run on a later loop iteration; it
  # does not return a page. What this loop is trying to do is "for each URL,
  # start a fetch, and when it finishes, parse it and queue its new links".
  # That is a chain of Futures (step 1 in the roadmap above), not a callback you
  # push into @pending.
  while (@pending) {
    $wave_num++;
    my @wave = @pending;
    @pending = ();
    my $wave_results = [];
    foreach my $url (@wave){
      push @pending, $self->loop->later
    }
    # WRONG: one loop_once processes whatever is ready for one iteration and
    # returns, probably before any response has arrived. Either run the loop
    # until a Future you hold is done (one place, at the top level), or do not
    # call it here at all. Sleeping/polling is how fetch_task did it before,
    # and it is the pattern to get rid of.
    $self->loop->loop_once(); 
    $self->logger->debug(sprintf('the wave had %d results', scalar(@$wave_results)));
  }

  # NOTE: with the shared hash as the source of truth, %page_index below is a
  # second copy of each page's ok/http_status. Consider reading those fields
  # straight from the hash while validating, and dropping this block. The
  # committed version needed it because MCE workers could not see the master's data.
  # RIGHT (as an idea): building %page_index from the parsed pages in the parent, then
  # validating against it, is unchanged from the committed version and still
  # right. @all_page_summaries is empty now only because nothing fills it:
  # whatever finishes a page's chain (fetch -> parse) should push its result here.
  my %page_index;
  for my $p (@all_page_summaries) {
    my $url = $p->{url} // next;
    $url = canon_url_string($url);

    # Store what you need for validation
    $page_index{$url} = {
      ok          => $p->{ok} ? 1 : 0,
      http_status => 0+ ($p->{http_status} // 0),
    };
  }
  # The report stage was commented out. Once Parser/Validator are composed again,
  # these come back as they were; the old code is in git (b8479fb).
  #local $LinkCheck::Role::Validator::CTX = {
  #  known_pages => \%seen,
  #  page_index  => \%page_index,
  #};

  # Final validation pass (anchors, cross-page checks, etc.)
  my @final;
  #@final = map { $self->validate_one($_) } @all_page_summaries;

  $self->_done(\@final);

}

sub _done ($self, $final_results) {

  # Print summary of broken links
  say "\n=== BROKEN LINKS SUMMARY ===\n";

  my $total_broken = 0;

  @{$final_results} =
    sort { $a->{source_url} cmp $b->{source_url} } $final_results->@*;

  foreach my $entry (@{$final_results}) {
    my $url = $entry->{source_url};

    my @broken_internal = @{ $entry->{broken_internal_links} // [] };
    my @broken_external = @{ $entry->{broken_external_links} // [] };
    my @broken_anchors  = @{ $entry->{broken_anchor_refs}    // [] };

    next unless (@broken_internal || @broken_external || @broken_anchors);

    say "Page: $url";

    if (@broken_internal) {
      say "  Broken internal links:";
      say "    - $_" for @broken_internal;
    }

    if (@broken_external) {
      say "  Broken external links:";
      say "    - $_" for @broken_external;
    }

    if (@broken_anchors) {
      say "  Broken anchor refs:";
      say "    - $_->{url}$_->{anchor}" for @broken_anchors;
    }

    say "";
    $total_broken++;
  }

  say $total_broken
    ? "Found broken links on $total_broken pages"
    : "No broken links found!";

}

1;
__END__
