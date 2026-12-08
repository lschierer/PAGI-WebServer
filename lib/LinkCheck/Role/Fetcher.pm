package LinkCheck::Role::Fetcher;
# cspell: disable
use v5.42;
use utf8::all;

use Mooish::Base -role;


use Future;
use IO::Async::Loop;
use Net::Async::HTTP;
use Scalar::Util qw(blessed);
use URI;



# HINT (big picture for this file): fetching is the part that does NOT need
# child processes. A fetch spends nearly all its time waiting on the network,
# and one process with one IO::Async::Loop can have hundreds of requests waiting
# at once. MCE needed 8 processes for that; you need 1. Keep fetching in the
# parent. Only CPU-heavy work (parsing, see Parser.pm) is worth a child process.
#
# Futures never run by themselves. A Future is a promise; only the loop makes
# progress. So a program has exactly ONE place that says "run the loop until
# this top-level Future is done" (e.g. $loop->await($f) or $f->get), and
# everything else just builds Futures and chains them with then/catch/etc.
sub _loop {
  state $loop;
  $loop //= IO::Async::Loop->new;
  return $loop;
}

sub _ua ($self) {
  state $ua;
  return $ua if $ua;

  $ua = Net::Async::HTTP->new(
    user_agent =>
      'Mozilla/5.0 (compatible; LinkChecker/1.0; +https://github.com)',
    timeout                  => 120,    # increased for slow pages
    max_redirects            => 5,
    # HINT: this limit is per Net::Async::HTTP object. Under MCE there were 8
    # workers, each with its own UA, so the crawl had up to 8 connections to the
    # site. With ONE UA in ONE process, a limit of 1 means every request to the
    # site is queued behind the previous one, i.e. a serial crawl (your notes
    # recorded ~12 minutes for that). To keep the old politeness level, the
    # number here should come from --workers. That is your call (it is a
    # politeness decision), but be aware of what 1 does now.
    max_connections_per_host => 1,
    pipeline                 => 0,
    stall_timeout            => 60,     # increased for slow pages
    close_after_request      => 0,      # better for stability
  );

  $self->_loop->add($ua);
  return $ua;
}

# WRONG / LEFTOVER: fetch_task is the MCE "task sub" with half of the MCE removed.
#  * Nothing calls it any more.
#  * It takes ONE url but is named and shaped like a batch processor.
#  * The while loop with loop_once(0.01) is a hand-written Future->wait_all that
#    polls. Polling is the thing the Future approach exists to remove. It also
#    runs the loop from inside a method, which breaks as soon as anything else
#    (the App, a parse call) is also driving the loop.
#  * `$_->get` on a failed Future throws. That is safe here only because
#    fetch_one turns every failure into a done result (see below).
# What replaces it: App asks fetch_one for a Future per URL and combines them
# (see the roadmap in App.pm). You can probably delete this sub.
sub fetch_task ($worker, $url) {

  $worker->logger->debug(sprintf('fetch task starting url is "%s"', $url));
  my @futures;
  push @futures, $worker->fetch_one($url);

  $worker->logger->debug(sprintf('there are %d futures after pushing the starting url', scalar(@futures)));
  
  my @results;
  while (@futures) {
    $worker->_loop->loop_once(0.01);

    my @ready = grep { $_->is_ready } @futures;
    @futures = grep { !$_->is_ready } @futures;

    push @results, map { $_->get } @ready;
  }

  return \@results;
}

# Bodies at least this big, on a response nobody will read, are not worth
# downloading: the request is cancelled, which closes the connection (the next
# request to the host reconnects). Smaller ones are drained to keep it open.
use constant ABORT_BODY_BYTES => 128 * 1024;

# Is the body of this response going to be used? get_handler reads it only for
# 2xx/3xx HTML (or untyped) responses, because only those are parsed.
sub _body_wanted ($response) {
  my $code = $response->code // 0;
  return 0 unless $code >= 200 && $code < 400;
  my $ct = $response->header('Content-Type');
  return (!$ct || $ct =~ m{text/html}i) ? 1 : 0;
}

# GET $u. Resolves with the response, whose content is filled in only when
# _body_wanted. Status, headers and the final request are always present.
# RIGHT: this is a good use of Futures. wait_any finishes when the FIRST of the
# two finishes and cancels the other, so finishing $header_f early cancels the
# transfer. Do keep that cancel behaviour in mind when you change anything here.
# RIGHT: deferring the cancel with loop->later (cancelling inside on_header
# gives "Spurious on_read of connection while idle") is the correct way to avoid closing a connection from inside
# its own read handler.
# HINT: `Future->new` makes a plain Future. A plain Future cannot be waited on:
# calling ->get on a pending one dies with "does not provide an ->await method".
# $loop->new_future makes one that knows how to run the loop. $header_f is
# only ever completed by the loop so this is fine today, but remember it if you
# ever call ->get on a Future you built yourself.
sub _get ($self, $u) {
  my $header_f  = Future->new;
  my $request_f = $self->_ua->do_request(
    method    => 'GET',
    uri       => $u,
    on_header => sub ($response) {
      if (_body_wanted($response)) {
        return sub {
          if (@_) { $response->add_content(@_); return }
          return $response;
        };
      }
      my $len = $response->header('Content-Length');
      # Not inside this callback: it runs within the connection's read handler,
      # and closing the connection from there leaves it reading a dead socket.
      $self->_loop->later(
        sub { $header_f->done($response) unless $header_f->is_ready })
        if defined $len && $len >= ABORT_BODY_BYTES;
      return sub { return if @_; return $response };    # drain and discard
    },
  );

  # wait_any cancels the loser, so an early $header_f cancels the transfer.
  return Future->wait_any($request_f, $header_f);
}

# RIGHT: retry with `delay_future` is the correct async way to "sleep". Never
# call sleep() (App.pm imports Time::HiRes::sleep): it would freeze the whole
# loop, and with it every other request in flight.
# RIGHT: because the catch handler returns a normal result, the Future returned
# here does not fail, so a caller combining many of these with wait_all/needs_all
# will not lose the other fetches because of one bad page.
# HINT: the `then` and `catch` callbacks here return plain hashes, which this
# version of Future tolerates, but the documented contract is "return a Future".
# Returning Future->done($res) makes the intent clear and survives upgrades.
# HINT (subtle): the catch sits AFTER the then, so an exception thrown by
# get_handler (e.g. in decoded_content) is treated like a network error and
# retried. Is that what you want? Try putting the catch where it only sees
# failures of _get.
# HINT (memory): $res->{body} is ~540KB for HTML. Once a page is handed to the
# parser, nothing should keep the body alive; ~1200 of them is the ~870MB cache
# you measured before.
sub fetch_one ($self, $url, $attempt = 0) {
  my $max_retries = 2;
  my $u           = blessed($url) && $url->isa('URI') ? $url : URI->new($url);
  $self->logger->debug(
    sprintf('fetch_one called for "%s", a %s', $u, blessed($u)));
  my $res = {
    url          => $u->as_string,
    ok           => 0,
    http_status  => 0,
    error        => undef,
    content_type => undef,
    body => undef,    # you can omit body if you only need headers in wave 1
  };

  return $self->_get($u)->then(sub ($response) {
    $self->get_handler($res, $u, $response);
  })->catch(
    sub ($err, @) {
      if ($attempt < $max_retries) {
        $self->logger->debug("fetch_one retry ${\($attempt+1)} for $u: $err");
        return $self->_loop->delay_future(after => 0.5 * (2**$attempt))
          ->then(sub { $self->fetch_one($u, $attempt + 1) });
      }
      $self->logger->debug(
        "fetch_one FAILED after ${\($attempt+1)} attempts for $u: $err");
      $self->get_err_handler($res, $u, $err);
    }
  );
}

sub get_handler ($self, $res, $u, $response) {
  $res->{http_status}  = $response->code // 0;
  $res->{content_type} = $response->header('Content-Type');

  # After a redirect the response's request is the last one made, and a browser
  # resolves the page's relative links against THAT URL, not the one first asked
  # for -- /dir redirected to /dir/ changes what "../x" means. Recorded only
  # when it differs, for the parser to use as its base.
  my $final = $response->request ? $response->request->uri : undef;
  $res->{final_url} = "$final" if $final && "$final" ne $u->as_string;

  if ($res->{http_status} >= 200 && $res->{http_status} < 400) {
    $res->{ok} = 1;

    # Only HTML is parsed (see Parser::parse_one, which makes the same test), so
    # the body of a PDF, ebook or image is not decoded or carried to the parser.
    # The status and content type are all the checker needs for those.
    my $ct = $res->{content_type};
    if (!$ct || $ct =~ m{text/html}i) {
      my $body = $response->decoded_content;
      # Ensure body is a proper UTF-8 string, not bytes
      utf8::decode($body) unless utf8::is_utf8($body);
      $res->{body} = $body;
    }
  }
  else {
    $res->{error} = "HTTP $res->{http_status}";
    $self->logger->debug(
      "fetch non-ok status for $u: HTTP $res->{http_status}");
  }

  # Debug logging for History page
  if ($u->as_string =~ m{/Harrypedia/History$}) {
    $self->logger->debug(
"Fetched History page: http_status=$res->{http_status}, ok=$res->{ok}, error="
        . ($res->{error} // 'none'));
  }

  return $res;
}

sub get_err_handler ($self, $res, $u, $err) {
  $res->{error} = "$err";

  # Debug logging for History page
  if ($u->as_string =~ m{/Harrypedia/History$}) {
    $self->logger->debug("Fetch failed for History page: error=$err");
  }

  return $res;
}

1;
__END__
