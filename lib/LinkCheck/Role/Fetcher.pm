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
    max_connections_per_host => 1,
    pipeline                 => 0,
    stall_timeout            => 60,     # increased for slow pages
    close_after_request      => 0,      # better for stability
  );

  $self->_loop->add($ua);
  return $ua;
}

sub fetch_task ($mce, $chunk_ref, $chunk_id) {

  state $worker_obj = LinkCheck::Worker->new();

  my @futures;
  for my $url (@$chunk_ref) {
    push @futures, $worker_obj->fetch_one($url);
  }

  my @results;
  while (@futures) {
    $worker_obj->_loop->loop_once(0.01);

    my @ready = grep { $_->is_ready } @futures;
    @futures = grep { !$_->is_ready } @futures;

    push @results, map { $_->get } @ready;
  }

  MCE->gather(\@results);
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
