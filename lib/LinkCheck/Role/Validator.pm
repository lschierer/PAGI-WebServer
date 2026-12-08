package LinkCheck::Role::Validator;
use v5.42;
use utf8::all;
# cspell: disable

use Mooish::Base -role;

use LinkCheck::Util qw(canon_url_string);

use URI;
use Scalar::Util qw(blessed);

# WRONG (now): LinkCheck/Worker.pm no longer exists, so this require dies as soon
# as App composes this role. The require only existed so that MCE workers could
# build a Worker. With no MCE and no Worker class it can go.
require LinkCheck::Worker;

# HINT: this package variable was how the master handed data to code that ran
# elsewhere. validate_one runs in the parent (it is only hash lookups, so a child
# process would cost more than it saves; your own notes record that), and
# the parent can simply pass what it knows as arguments. You may find a global is
# no longer needed. If you keep it, note `local` in App::execute only lasts
# until that sub returns.
#
# context slot for data from the master
our $CTX;
sub ctx () {$CTX}

sub validate_one($self, $item) {
  my $ctx         = LinkCheck::Role::Validator::ctx();
  my $known_pages = $ctx->{known_pages};                 # plain hashref
  my $page_index  = $ctx->{page_index};                  # plain hashref

  my $source_url = $item->{url} // '(unknown)';

  my $entry = {
    source_url                 => $source_url,
    broken_internal_links      => [],
    broken_external_links      => [],
    broken_anchor_refs         => [],
    successfull_internal_links => [],
    successfull_external_links => [],
    successfull_anchor_refs    => [],
  };

  my $di = $item->{discovered_internal} // [];
  my $de = $item->{discovered_external} // [];

  $self->logger->debug(sprintf(
    'validating "%s" with %d discovered links',
    $source_url, scalar(@$di) + scalar(@$de),
  ));

  foreach my $link (@{$di}) {
    my $canon = canon_url_string($link);
    unless (defined $canon && length $canon) {
      push @{ $entry->{broken_internal_links} }, $link;
      next;
    }

    unless ($known_pages->{$canon}) {
      $self->logger->debug(
        "Link $link marked broken: not in known_pages (canon: $canon)");
      push @{ $entry->{broken_internal_links} }, $link;
      next;
    }

    my $t = $page_index->{$canon};
    unless ($t && ref($t) eq 'HASH') {
      $self->logger->debug(
        "Link $link marked broken: missing page_index entry (canon: $canon)");
      push @{ $entry->{broken_internal_links} }, $link;
      next;
    }

    if ($t->{ok} == 0) {
      $self->logger->debug(
        "Link $link marked broken: page_index indicates failure (ok is 0)");
      push @{ $entry->{broken_internal_links} }, $link;
      next;
    }

    my $status = $t->{http_status} // 0;
    # not authorized means the page exists,
    # that's a success code for a crawler
    if ($status >= 200 && ($status < 400 || $status == 401)) {
      push @{ $entry->{successfull_internal_links} }, $link;
    }
    else {
      push @{ $entry->{broken_internal_links} }, $link;
    }
  }

  # TODO: external links
  # TODO: anchors
  # TODO: anchor refs

  return $entry;
}

1;
__END__
