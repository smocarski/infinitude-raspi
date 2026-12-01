package Infinitude::Carrier;

# Pushes locally-made changes up to Carrier's cloud.
#
# Carrier authenticates *thermostats* with OAuth 1.0a HMAC-SHA1 signed by
# secrets held in firmware, so Infinitude cannot impersonate the stat. It can
# however authenticate as the *account owner*, which is what Carrier's own
# mobile app does, and that path accepts writes. Carrier then pushes the change
# down to the thermostat through the existing carrier_changes path.
#
# Local writes are never gated on this succeeding: callers apply the change
# locally first and only then mark a field dirty here. If Carrier is
# unreachable the change still reaches the thermostat, which is the whole point
# of Infinitude sitting in the middle.

use strict;
use warnings;
use feature ':5.10';

use Mojo::JSON qw/encode_json/;
use Scalar::Util qw/blessed/;
use Mojo::UserAgent;
use Mojo::IOLoop;
use Mojo::Promise;
use Digest::MD5 qw/md5_hex/;
use Try::Tiny;
use XML::Simple::Minded;

our $LOGIN_URL = 'https://dataservice.infinity.iot.carrier.com/graphql-no-auth';
our $GQL_URL   = 'https://dataservice.infinity.iot.carrier.com/graphql';
our $SSO_URL   = 'https://sso.carrier.com/oauth2/default/v1/token';
our $CLIENT_ID = '0oa1ce7hwjuZbfOMB4x7';

# Retry policy. On 2026-10-21 one setpoint mutation got HTTP 400 and the whole
# five-mutation batch was re-sent every ~11s for hours: no backoff, no cap, no
# record of why Carrier refused, and has_pending stuck true, so every pull from
# Carrier was thrown away as "local changes still pending" too.
#
# A 4xx (other than 401) is Carrier saying no; asking again changes nothing,
# so that key is dropped. Anything else - transport errors, 5xx, a 401 that a
# fresh login may cure - backs off exponentially up to this cap.
our $BACKOFF_CAP = 15 * 60;
# After failing this long, the queue stops holding off pulls. Carrier's state
# then lands in systems.xml, and since every push reads current truth from
# systems.xml, the next retry sends back what Carrier already has - so a
# long outage resolves itself instead of locking the pull path forever.
our $GIVE_WAY_AFTER = 30 * 60;
# Enough of a refused response to say why, without logging a whole page.
our $BODY_LOG_MAX = 500;

my %MUTATION = (
    updateInfinityConfig =>
        'mutation updateInfinityConfig($input: InfinityConfigInput!)'
      . ' { updateInfinityConfig(input: $input) { etag } }',
    updateInfinityZoneActivity =>
        'mutation updateInfinityZoneActivity($input: InfinityZoneActivityInput!)'
      . ' { updateInfinityZoneActivity(input: $input) { etag } }',
    updateInfinityZoneConfig =>
        'mutation updateInfinityZoneConfig($input: InfinityZoneConfigInput!)'
      . ' { updateInfinityZoneConfig(input: $input) { etag } }',
);

my $LOGIN_Q =
    'mutation assistedLogin($input: AssistedLoginInput!) {'
  . ' assistedLogin(input: $input) { success status errorMessage'
  . ' data { token_type expires_in access_token scope refresh_token } } }';

sub new {
    my ($class, %args) = @_;

    my $store  = $args{store}  or die "Carrier: store required";
    my $config = $args{config} or die "Carrier: config required";

    return bless { enabled => 0 }, $class
        unless $config->{carrier_user} and $config->{carrier_pass};

    my $ua = $args{ua} || Mojo::UserAgent->new;
    $ua->connect_timeout(15)->inactivity_timeout(30);

    my $self = bless {
        enabled     => 1,
        store       => $store,
        config      => $config,
        log         => $args{log},
        ua          => $ua,
        # Queue state is deliberately in-memory: see _tick. Tokens are too,
        # so that no bearer token is ever written to a store key that
        # /*catchall would happily serve to anyone who can reach the box.
        dirty       => {},
        seq         => 0,
        inflight    => 0,
        last_change => 0,
        last_push   => 0,
        # `//` not `||`: 0 is a legitimate value meaning "no delay", and the
        # surrounding house style of `||` would silently turn it into the
        # default.
        push_delay  => $config->{carrier_push_delay}   // 5,
        min_interval=> $config->{carrier_min_interval} // 10,
        dryrun      => $config->{carrier_dryrun},
    }, $class;

    return $self;
}

sub enabled { shift->{enabled} }

sub _log {
    my ($self, $level, $msg) = @_;
    return unless $self->{log};
    $self->{log}->$level($msg);
}

# Unwrap single-element arrays from the XML->JSON mapping
sub _v {
    my $val = shift;
    return '' unless defined $val;
    $val = $val->[0] if ref($val) eq 'ARRAY' && @$val == 1;
    return '' if ref($val) eq 'HASH' && !keys %$val;
    # An empty element (<otmr/>, an empty <holdActivity/>) comes back from
    # XML::Simple::Minded's accessors as a node wrapping an empty hash, not a
    # plain hash - and stringifies as a whole document, '<?xml ...?><opt/>'.
    # Without this, every indefinite hold pushed that string to Carrier as its
    # otmr instead of null. Text leaves ("15:45", "on") are plain scalars.
    if (blessed($val) && $val->isa('XML::Simple::Minded')) {
        my $struc = $val->_struc;
        return '' if !defined $struc or (ref $struc and !%$struc);
    }
    return "$val";
}

# Carrier's GraphQL types htsp/clsp as String. A JSON number is refused with
# HTTP 400 "String cannot represent a non string value: 58" (boulderpi,
# 2026-12-01) - and a refused setpoint is dropped, so Carrier's old value came
# back down on the next pull: every lab setback reverted. Send the text form
# the thermostat and Carrier use themselves ("68.0"), built by sprintf so
# Mojo::JSON quotes it rather than sniffing it as a number.
sub _temp {
    my $v = _v(shift);
    return undef if $v eq '';
    return sprintf('%.1f', $v);
}

# --------------------------------------------------------------- dirty tracking

# Called from Infinitude.pm's domain methods AFTER the local write. Never
# issues a request itself: a slider drag calls set_zone_setpoint many times a
# second, and concurrent non-blocking writes can land out of order, which would
# leave Carrier holding an intermediate value and echo it back over the newer
# local one.
sub mark_dirty {
    my ($self, $key) = @_;
    return unless $self->{enabled};
    $self->{dirty}{$key} = 1;
    $self->{seq}++;
    $self->{last_change} = time;
    return;
}

# The web UI does not use the domain methods: every edit is a whole-document
# save through POST /systems/infinitude. Reduce a document to the fields we can
# actually push, so a save can be diffed into the same dirty keys mark_dirty
# would have set.
sub _summary {
    my ($self, $xml) = @_;
    my %s;
    my $cfg = $xml->system->config or return \%s;
    $s{mode} = _v($cfg->mode);

    my $zones = $cfg->zones->zone;
    $zones = [$zones] unless ref($zones) eq 'ARRAY';
    for my $z (@$zones) {
        my $id = _v($z->id);
        next if $id eq '';
        $s{"zone_${id}_hold"} =
            join '|', map { _v($z->$_) } qw/hold holdActivity otmr/;

        my $acts = $z->activities->activity;
        $acts = [$acts] unless ref($acts) eq 'ARRAY';
        for my $act (@$acts) {
            next unless _v($act->id) eq 'manual';
            $s{"zone_${id}_setpoint"} = _v($act->htsp) . '|' . _v($act->clsp);
            $s{"zone_${id}_fan"}      = _v($act->fan);
        }
    }
    return \%s;
}

sub mark_from_diff {
    my ($self, $before, $after) = @_;
    return unless $self->{enabled};
    return unless defined $after and length $after;

    my $b = try { $self->_summary(XML::Simple::Minded->new($before // '')) };
    my $a = try { $self->_summary(XML::Simple::Minded->new($after)) };
    unless ($a) {
        $self->_log(error => 'Carrier cloud: could not diff saved document');
        return;
    }
    $b ||= {};

    my @changed;
    for my $key (sort keys %$a) {
        next if defined $b->{$key} and $b->{$key} eq $a->{$key};
        push @changed, $key;
        $self->mark_dirty($key);
    }
    $self->_log(info => 'Carrier cloud: document save changed ' . join(', ', @changed))
        if @changed;
    return scalar @changed;
}

sub start {
    my $self = shift;
    return unless $self->{enabled};
    $self->{timer} ||= Mojo::IOLoop->recurring(2 => sub { $self->tick });
    $self->_log(info => 'Carrier cloud push enabled for '
        . ($self->_serial // 'unknown serial')
        . ($self->{dryrun} ? ' (DRY RUN)' : ''));
    return $self;
}

# ------------------------------------------------------------------- the queue

sub tick {
    my $self = shift;
    return unless $self->{enabled};
    return if $self->{inflight};
    return unless %{ $self->{dirty} };

    my $now = time;
    # Quiet period: coalesce a burst of edits into one write.
    return if $now - $self->{last_change} < $self->{push_delay};
    # Floor between pushes so a runaway automation can't hammer Carrier.
    # Silent: at debug level this line alone was a third of the log while a
    # push was failing.
    return if $now - $self->{last_push} < $self->{min_interval};
    # Backing off after a transient failure.
    return if $now < ($self->{retry_at} // 0);

    my $seq  = $self->{seq};
    my @keys = sort keys %{ $self->{dirty} };
    $self->{dirty}     = {};
    $self->{inflight}  = 1;
    $self->{last_push} = $now;

    my @muts = $self->_mutations_for(@keys);
    unless (@muts) {
        $self->{inflight} = 0;
        return;
    }

    $self->_log(info => 'Carrier cloud: pushing ' . scalar(@muts)
        . ' mutation(s) for: ' . join(', ', @keys));

    # Chained, never parallel. Ordering is then guaranteed by construction.
    # Note `for my $m`: a statement-modifier `for` would alias the global $_,
    # which has long since moved on by the time a promise actually resolves.
    # $done counts the mutations Carrier accepted, so a failure knows which
    # one failed and which never ran.
    my $done = 0;
    my $p = Mojo::Promise->resolve;
    for my $m (@muts) {
        $p = $p->then(sub { $self->_mutate_p($m->[0], $m->[1]) })
               ->then(sub { $done++ });
    }

    $p->then(sub {
        $self->_log(info => 'Carrier cloud: push complete');
        $self->_record_pushed_hash;
        delete @{$self}{qw/failures retry_at failing_since/};
    })->catch(sub {
        my $err = shift // 'unknown error';
        # Local state is already correct; this only means Carrier is behind.
        # Keys whose mutations succeeded are not re-sent.
        my ($failed, @unsent) = @muts[$done .. $#muts];
        my %requeue = map { $_->[2] => 1 } @unsent;
        my $why = ref $err eq 'HASH' ? $err->{message} : do { chomp $err; $err };
        unless ($failed) {
            # Every mutation landed; only the bookkeeping after them threw.
            $self->_log(error => "Carrier cloud: pushed, but recording it failed: $why");
            return;
        }

        if (ref $err eq 'HASH' and $err->{permanent}) {
            # Dropping it means Carrier's value stands: the next pull brings it
            # back down to the thermostat. That is the honest outcome of a
            # refusal - better than a local value Carrier will never accept.
            $self->_log(error => "Carrier cloud refused $failed->[0] for '$failed->[2]',"
                . " dropping it (Carrier's value stands): $why");
            # Nothing was wrong with the connection, so the rest go at once.
            delete $requeue{ $failed->[2] };
        }
        else {
            $requeue{ $failed->[2] } = 1;
            my $n = ++$self->{failures};
            # min_interval may be 0 ("no floor"); backoff still needs a base.
            my $wait = ($self->{min_interval} || 10) * 2 ** ($n - 1);
            $wait = $BACKOFF_CAP if $wait > $BACKOFF_CAP;
            $self->{retry_at} = time + $wait;
            $self->{failing_since} //= $now;
            $self->_log(error => "Carrier cloud push failed ($failed->[0]):"
                . " $why; retry $n in ${wait}s");
        }
        $self->{dirty}{$_} = 1 for keys %requeue;
    })->finally(sub {
        $self->{inflight} = 0;
        if ($self->{seq} != $seq) {
            # Something changed while we were in flight. Re-mark so the next
            # tick re-reads current values and sends the newer state.
            $self->{dirty}{$_} = 1 for @keys;
            $self->_log(info => 'Carrier cloud: changed during push, re-sending');
        }
    });

    return;
}

# ------------------------------------------------------------------- mutations

sub _serial {
    my $self = shift;
    return $self->{serial} if $self->{serial};
    my $s = $self->{config}{carrier_serial};
    unless ($s) {
        for my $k ($self->{store}->get_keys) {
            if ($k =~ /^req-systems-([^-]+)-status\.txt$/) { $s = $1; last }
        }
    }
    return $self->{serial} = $s;
}

sub _manual_activity {
    my ($self, $xml, $zone_id) = @_;
    my $zone = $xml->system->config->zones->zone->[$zone_id - 1] or return undef;
    for my $activity (@{ $zone->activities->activity }) {
        return $activity if $activity->id eq 'manual';
    }
    return undef;
}

# Values are read from systems.xml HERE, at push time, never captured when the
# setter ran. That makes a coalesced or retried push idempotent and
# self-correcting: it always carries current truth.
sub _mutations_for {
    my ($self, @keys) = @_;

    my $serial = $self->_serial;
    unless ($serial) {
        $self->_log(error => 'Carrier cloud: no serial configured or detected');
        return ();
    }

    my $xml = try { XML::Simple::Minded->new($self->{store}->get('systems.xml')) };
    unless ($xml) {
        $self->_log(error => 'Carrier cloud: systems.xml unreadable');
        return ();
    }

    my @out;
    for my $key (@keys) {
        if ($key eq 'mode') {
            my $mode = _v($xml->system->config->mode);
            push @out, [ updateInfinityConfig => { serial => $serial, mode => $mode }, $key ]
                if $mode ne '';
        }
        elsif (my ($z, $what) = $key =~ /^zone_(\d+)_(setpoint|fan)$/) {
            my $a = $self->_manual_activity($xml, $z);
            unless ($a) {
                $self->_log(error => "Carrier cloud: no manual activity for zone $z");
                next;
            }
            my %input = (serial => $serial, zoneId => "$z", activityType => 'manual');
            if ($what eq 'setpoint') {
                $input{htsp} = _temp($a->htsp);
                $input{clsp} = _temp($a->clsp);
                next unless defined $input{htsp} or defined $input{clsp};
            }
            else {
                my $fan = _v($a->fan);
                next if $fan eq '';
                $input{fan} = $fan;
            }
            push @out, [ updateInfinityZoneActivity => \%input, $key ];
        }
        elsif (my ($hz) = $key =~ /^zone_(\d+)_hold$/) {
            my $zone = $xml->system->config->zones->zone->[$hz - 1] or next;
            push @out, [ updateInfinityZoneConfig => {
                serial       => $serial,
                zoneId       => "$hz",
                hold         => _v($zone->hold),
                holdActivity => _v($zone->holdActivity),
                otmr         => (_v($zone->otmr) eq '' ? undef : _v($zone->otmr)),
            }, $key ];
        }
        else {
            # set_zone_hold accepts 'wholeHouse', which has no Carrier zoneId.
            $self->_log(info => "Carrier cloud: no mutation for '$key', skipping");
        }
    }
    return @out;
}

sub _mutate_p {
    my ($self, $name, $input) = @_;

    if ($self->{dryrun}) {
        $self->_log(info => "Carrier cloud DRYRUN $name " . encode_json($input));
        return Mojo::Promise->resolve;
    }

    my $query = $MUTATION{$name} or return Mojo::Promise->reject("unknown mutation $name");

    return $self->_token_p->then(sub {
        my $auth = shift;
        $self->{ua}->post_p($GQL_URL =>
            { Authorization => $auth, 'Content-Type' => 'application/json' } =>
            json => { query => $query, variables => { input => $input } });
    })->then(sub {
        my $tx   = shift;
        my $res  = $tx->res;
        my $json = $res->json;
        unless ($res->is_success) {
            my $code = $res->code // 0;
            my $body = $res->body // '';
            $body =~ s/\s+/ /g;
            $body = substr($body, 0, $BODY_LOG_MAX) . '...' if length $body > $BODY_LOG_MAX;
            # A hashref so tick can tell "Carrier said no" from "couldn't ask".
            # 401 is a token problem, and the next attempt logs in afresh.
            if ($code == 401) {
                delete $self->{token};
            }
            die {
                permanent => ($code >= 400 && $code < 500 && $code != 401) ? 1 : 0,
                message   => "HTTP $code" . (length $body ? " $body" : '')
                    . ' for ' . encode_json($input),
            };
        }
        # A GraphQL error is usually a validation answer about this input, so
        # as final as a 4xx - unless it is about the session, which a fresh
        # login can cure.
        if ($json && $json->{errors}) {
            my $errors = encode_json($json->{errors});
            my $auth   = $errors =~ /unauthori[sz]ed|unauthenticated|token|expired/i;
            delete $self->{token} if $auth;
            die { permanent => $auth ? 0 : 1, message => "GraphQL: $errors for "
                . encode_json($input) };
        }
        my $etag = eval { $json->{data}{$name}{etag} };
        $self->_log(info => "Carrier cloud $name ok" . ($etag ? " etag=$etag" : ''));
        return 1;
    });
}

# ----------------------------------------------------------------------- token

# Tokens live in memory only. Persisting them would mean writing a bearer
# token to a CHI key that /*catchall serves unauthenticated; a fresh login on
# restart costs one request and avoids that entirely.
sub _token_p {
    my $self = shift;

    return Mojo::Promise->resolve($self->{token})
        if $self->{token} and time < ($self->{token_exp} // 0) - 60;

    if (my $refresh = $self->{refresh_token}) {
        return $self->_refresh_p($refresh)->catch(sub {
            $self->_log(info => 'Carrier cloud: refresh failed, doing full login');
            $self->_login_p;
        });
    }
    return $self->_login_p;
}

sub _store_token {
    my ($self, $data) = @_;
    die "no access_token in response\n" unless $data && $data->{access_token};
    $self->{token}         = ($data->{token_type} // 'Bearer') . ' ' . $data->{access_token};
    $self->{token_exp}     = time + ($data->{expires_in} // 3600);
    $self->{refresh_token} = $data->{refresh_token} if $data->{refresh_token};
    return $self->{token};
}

sub _login_p {
    my $self = shift;
    my $c = $self->{config};
    $self->_log(info => 'Carrier cloud: logging in');
    return $self->{ua}->post_p($LOGIN_URL =>
        { 'Content-Type' => 'application/json' } =>
        json => {
            query     => $LOGIN_Q,
            variables => { input => {
                username => $c->{carrier_user},
                password => $c->{carrier_pass},
            } },
        })->then(sub {
            my $json = shift->res->json;
            die 'login: ' . encode_json($json->{errors}) . "\n"
                if $json && $json->{errors};
            my $login = $json && $json->{data} && $json->{data}{assistedLogin}
                or die "login: unexpected response shape\n";
            die 'login: ' . ($login->{errorMessage} // 'failed') . "\n"
                unless $login->{data};
            return $self->_store_token($login->{data});
        });
}

sub _refresh_p {
    my ($self, $refresh) = @_;
    return $self->{ua}->post_p($SSO_URL => form => {
        client_id     => $CLIENT_ID,
        grant_type    => 'refresh_token',
        refresh_token => $refresh,
        scope         => 'offline_access',
    })->then(sub {
        my $res = shift->res;
        die "refresh: HTTP " . ($res->code // 0) . "\n" unless $res->is_success;
        return $self->_store_token($res->json);
    });
}

# ------------------------------------------------------------- echo detection

# Carrier echoes our own writes back down via the carrier_changes path. Record
# what we last pushed so that echo can be recognised rather than treated as a
# foreign change. Numbers are normalised because Carrier may return 78 as
# "78.0" - comparing raw strings would make every push look foreign.
sub config_digest {
    my ($class, $xml_string) = @_;
    return '' unless defined $xml_string and length $xml_string;
    my $canon = try { XML::Simple::Minded->new($xml_string) . '' };
    return '' unless defined $canon and length $canon;
    $canon =~ s{>(\s*-?\d+)\.0+(\s*)<}{>$1$2<}g;    # 78.0 -> 78
    return md5_hex($canon);
}

sub _record_pushed_hash {
    my $self = shift;
    my $cfg = try {
        my $xml = XML::Simple::Minded->new($self->{store}->get('systems.xml'));
        XML::Simple::Minded->new({ config => $xml->system->config }) . '';
    };
    return unless defined $cfg and length $cfg;
    $self->{store}->set(carrier_pushed_hash => __PACKAGE__->config_digest($cfg));
    return;
}

# True while local intent has not yet reached Carrier. The pull path must not
# overwrite systems.xml in that window: Carrier is by definition answering with
# pre-change state, and persisting it would silently discard the user's input.
sub has_pending {
    my $self = shift;
    return 0 unless $self->{enabled};
    # A queue that has failed for $GIVE_WAY_AFTER no longer holds off pulls.
    return 0 if $self->{failing_since}
        and time - $self->{failing_since} > $GIVE_WAY_AFTER;
    return ($self->{inflight} or %{ $self->{dirty} }) ? 1 : 0;
}

1;
