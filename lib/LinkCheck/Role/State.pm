package LinkCheck::Role::State;
# cspell: disable
use v5.42;
use Mooish::Base -role;
use Types::Standard ();
use Type::Utils qw(declare as);
require Hash::SharedMem;
require Path::Tiny;

use LinkCheck::Util qw(canon_uri);

# DESIGN DECISION: the shared hash is the SINGLE SOURCE OF TRUTH for the status
# of every URL. Nothing else (plain %seen, per-process flags) may be the
# authority on "where is this URL?". Memory in the parent may hold only
#   (a) handles that cannot be stored: Futures in flight, the loop, the UA, and
#   (b) caches that can be rebuilt from the hash (e.g. the queue of URLs to
#       start next = every URL whose state is 'seen'). If cache and hash
#       disagree, the hash wins.
#
# HINT (state machine): the old MCE version declared these states but never
# really used them (its _new_item called methods that did not exist), so
# they are worth redefining. Suggested states, in order:
#   seen        -> known, nothing fetched yet
#   fetching    -> a request is in flight
#   fetched     -> body stored, waiting to be parsed
#   parsing     -> a child owns it, do not start it again
#   parsed      -> result stored (discovered links)
#   queued      -> its discovered links have been added as 'seen' entries
#   validated   -> END STATE: broken links known
#   failed      -> END STATE: gave up (after retries); keep the error text
# A state names something that is true of the URL right now, not an action.
#
# HINT (transition table): write the legal moves down as data, once, e.g. a hash
# of from-state => [allowed to-states]. Then have ONE helper, something like
# transition($url, $from, $to), that checks the table and does shash_cset on
# the state key ("only change it if it still says $from"). Everything else calls
# the helper and never writes the state key directly. A move that is not in the
# table, or whose cset returns false, should be logged loudly: either a bug or
# two actors racing, and you want to hear about both.
#
# HINT (key layout): one key per field, so a state check never has to decode
# a 540KB body:
#   state\0$url   the state string (the key the helper compare-and-sets)
#   body\0$url    Sereal blob, delete after parse
#   result\0$url  Sereal blob from parse_one
#   error\0$url   last error text
# Look at shash_key_ge / shash_group_get_hash in the module docs for "list every
# URL in state X" without a separate index.
#
# HINT (validation is not per page): to call a link dead you need the settled
# status of the page it points to, and that may not be fetched yet. 'validated'
# can only be reached for a page once every page it links to is in 'parsed' or
# later (or 'failed'). Decide whether that is a final phase after the crawl or a
# check each time a page settles.
#
# HINT (stale states): a state describes work that must really be happening.
# A child that died, a Future that failed, or a crashed earlier run leaves URLs
# stuck in 'fetching' or 'parsing' with nothing behind them. Handle it in both
# places:
#   * when a Future for a URL fails (or the child exits non-zero), move that
#     URL back to the state before the failed step (or to 'failed' after N
#     tries). Keep a retry count in its own key.
#   * at startup, if the directory survived a previous run, reset every
#     'fetching' to 'seen' and every 'parsing' to 'fetched' (the body is still
#     stored) BEFORE starting any work.
# This is needed even without a shared hash; with one store it is one function.
#our $STATES = [qw(
#  unchecked fetching  pending-parse
#  parsing   parsed    validating
#  completed
#)];

#declare 'LinkCheckState', as Types::Standard::Enum [$STATES->@*];  ###<- line 15

# RIGHT: keeping the tempdir object in an attribute is correct. Path::Tiny
# deletes the directory when the object is destroyed, so the object must live
# as long as the crawl does.
has field temp_dir => (
  default   => sub {
    my $self = shift;
    my $temp = Path::Tiny->tempdir();
    return $temp;
  },
  is  => 'ro',
);

# WRONG (currently): everything in the default sub is commented out, so a call
# to ->shared_hash returns undef, and the first shash_set on it will die.
# Things to sort out when you restore it:
#  * `require Hash::SharedMem` does not import shash_open. Either call it by its
#    full name or `use Hash::SharedMem qw(shash_open shash_get ...)`.
#  * The argument to shash_open is a DIRECTORY that Hash::SharedMem creates
#    ("rwc" = read, write, create). It must not already exist as a plain file.
#  * Decide up front: a real directory (kept after the run; enables resume after
#    a crash, and needs the startup reset described above) or a tempdir (simpler,
#    always starts clean). If you keep it, a run that finds an existing directory
#    must decide whether to resume or start over, and say which on the log.
#  * Open it ONCE in the parent, BEFORE you fork any child. The module docs
#    ("Forking") say a handle is duplicated by fork and both processes then
#    share the same underlying hash. That is what makes this a replacement for
#    MCE::Shared: no server process, no IPC round trip per access.
#  * Keys and values must be octet strings (chars <= U+FF). A decoded HTML body
#    or a URL with wide characters will die. Serialise structures first (Sereal
#    is already a dependency of this project) and keep keys ASCII (the canonical
#    URL string is).
#  * Each single operation is atomic, but "read, change, write" is NOT. For
#    "have I seen this URL?" look at shash_gset (atomic swap, returns the old
#    value) or shash_cset (compare-and-set). Ask yourself first whether a
#    plain Perl hash in the parent is enough. (Decided: no. A second copy of
#    "seen" is a second source of truth. Use shash_gset on the state key:
#    its old value is undef only for the first caller, so that caller alone
#    gets to add the URL.)
has field shared_hash => (
  is        => 'ro',
  lazy      => 1,
  default   => sub {
    #my $self = shift;
    #my $file = $self->temp_dir->child('shared_hash');
    #my $shash = Hash::SharedMem::shash_open($file->stringify(),'rwc');
    #return $shash;
  },
);

# HINT: Fetcher.pm has its own `_loop`. IO::Async::Loop->new happens to return
# the same object each time, so the two copies agree today, but you have two
# names for one thing, and this file never loads IO::Async::Loop (it only works
# because Fetcher does). Pick ONE home for the loop, a lazy attribute is the
# usual choice, and use it everywhere.
#
# The key rule: ONE loop, owned by the parent process. Child processes must not
# run it. They only compute and exit (or return a value to the parent).
sub loop {
  state $loop;
  $loop //= IO::Async::Loop->new;
  return $loop;
}

1;
__END__
