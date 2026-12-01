use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";

use Test::More;
use CHI;
use File::Temp qw/tempdir/;
use Mojo::IOLoop;
use Mojo::JSON ();
use Mojo::Promise;
use Path::Tiny;

BEGIN { use_ok('Infinitude::Carrier') }

# Hermetic: uses the committed fixture, never the live state/ directory.
my $FIXTURE = path("$FindBin::Bin/systems17.raw")->slurp;

# --- Mocks --------------------------------------------------------------

package MockUA {
    sub new { bless { posts => [], fail => 0 }, shift }
    sub connect_timeout    { shift }
    sub inactivity_timeout { shift }
    sub posts { shift->{posts} }
    sub mutations {
        my $s = shift;
        return [ grep { ($_->{query} // '') =~ /mutation updateInfinity/ } @{ $s->{posts} } ];
    }
    sub post_p {
        my ($self, $url, @rest) = @_;
        my $body = ref($rest[-1]) eq 'HASH' ? $rest[-1] : {};
        push @{ $self->{posts} }, { url => $url, %$body };
        return Mojo::Promise->new->reject("mock failure\n") if $self->{fail};
        my $name = ($body->{query} // '') =~ /mutation (\w+)/ ? $1 : 'assistedLogin';
        # status => { mutationName => [code, body] } answers that one mutation
        # with an HTTP error; everything else succeeds.
        my $err = ($self->{status} // {})->{$name};
        return Mojo::Promise->new->resolve(MockTx->new(MockRes->new($name, @{ $err // [] })));
    }
}
package MockRes {
    sub new { bless { n => $_[1], code => $_[2] // 200, body => $_[3] // '' }, $_[0] }
    sub is_success { $_[0]{code} < 400 }
    sub code       { $_[0]{code} }
    sub body       { $_[0]{body} }
    sub json {
        my $s = shift;
        return { data => { assistedLogin => { success => 1, data => {
            token_type => 'Bearer', access_token => 'AAA',
            expires_in => 3600,     refresh_token => 'RRR' } } } }
            if $s->{n} eq 'assistedLogin';
        return { data => { $s->{n} => { etag => 'etag-' . $s->{n} } } };
    }
}
package MockTx {
    sub new { bless { r => $_[1] }, $_[0] }
    sub res { shift->{r} }
}
package main;

sub make {
    my %extra = @_;
    my $dir   = tempdir(CLEANUP => 1);
    my $store = CHI->new(driver => 'File', root_dir => $dir, depth => 0,
                         max_key_length => 256, namespace => '');
    $store->set('systems.xml', $FIXTURE);
    my $ua = MockUA->new;
    my $c  = Infinitude::Carrier->new(
        store  => $store,
        ua     => $ua,
        config => {
            carrier_user   => 'u',
            carrier_pass   => 'p',
            carrier_serial => 'TESTSERIAL',
            # 0 is meaningful here; the module uses // so it survives
            carrier_push_delay   => 0,
            carrier_min_interval => 0,
            %extra,
        },
    );
    return ($c, $ua, $store);
}

# Captures what the module logs, so tests can assert on what an operator sees.
package MockLog {
    sub new { bless { lines => [] }, shift }
    sub AUTOLOAD {
        our $AUTOLOAD;
        my ($self, $msg) = @_;
        (my $level = $AUTOLOAD) =~ s/.*:://;
        return if $level eq 'DESTROY';
        push @{ $self->{lines} }, [ $level, $msg ];
    }
    sub errors { [ map { $_->[1] } grep { $_->[0] eq 'error' } @{ shift->{lines} } ] }
}
package main;

# Let queued promise callbacks run. Nothing does real I/O.
sub settle { Mojo::IOLoop->one_tick for 1 .. 60 }

subtest 'disabled without credentials' => sub {
    my $c = Infinitude::Carrier->new(store => 1, config => {});
    ok(!$c->enabled, 'not enabled');
    $c->mark_dirty('mode');
    ok(!$c->has_pending, 'mark_dirty is a no-op when disabled');
};

subtest 'setpoints are sent as Carrier text' => sub {
    # MQTT writes "58"; the thermostat writes "68.0". Both go out as "N.N".
    is(Infinitude::Carrier::_temp('58'),   '58.0', 'integer text gains .0');
    is(Infinitude::Carrier::_temp(['68.0']), '68.0', 'Carrier text unchanged');
    is(Infinitude::Carrier::_temp('21.5'), '21.5', 'half degrees kept');
    is(Infinitude::Carrier::_temp(''),     undef,  'empty is undef');
};

subtest 'mutations built from systems.xml' => sub {
    my ($c) = make();
    my @m = $c->_mutations_for(qw/mode zone_1_setpoint zone_1_fan zone_1_hold/);
    is(scalar @m, 4, 'four mutations');

    my ($cfg) = grep { $_->[0] eq 'updateInfinityConfig' } @m;
    is($cfg->[1]{mode},   'auto',       'mode read from the document');
    is($cfg->[1]{serial}, 'TESTSERIAL', 'serial applied');

    my ($sp) = grep { defined $_->[1]{htsp} } @m;
    is($sp->[0], 'updateInfinityZoneActivity', 'setpoint uses zone activity');
    is($sp->[1]{activityType}, 'manual', 'activityType is manual');
    is($sp->[1]{zoneId}, '1', 'zoneId is the 1-based index');
    like($sp->[1]{htsp}, qr/^\d+\.\d$/, 'htsp is Carrier text, e.g. 68.0');
    like($sp->[1]{clsp}, qr/^\d+\.\d$/, 'clsp is Carrier text, e.g. 80.0');
    # Carrier's schema types these as String and refuses a JSON number (400).
    my $wire = Mojo::JSON::encode_json($sp->[1]);
    like($wire, qr/"htsp":"\d+\.\d"/, 'htsp goes on the wire quoted');
    like($wire, qr/"clsp":"\d+\.\d"/, 'clsp goes on the wire quoted');

    my ($hold) = grep { $_->[0] eq 'updateInfinityZoneConfig' } @m;
    is($hold->[1]{hold}, 'off', 'hold read from the zone');
};

subtest 'coalescing: a burst produces one push' => sub {
    my ($c, $ua) = make();
    $c->mark_dirty('zone_1_setpoint') for 1 .. 10;
    is(scalar @{ $ua->posts }, 0, 'nothing sent before the tick');
    $c->tick;
    settle();
    is(scalar @{ $ua->mutations }, 1, 'ten marks collapsed into one mutation');
};

subtest 'single-flight: nothing issued while in flight' => sub {
    my ($c, $ua) = make();
    $c->{inflight} = 1;
    $c->mark_dirty('mode');
    $c->tick;
    is(scalar @{ $ua->posts }, 0, 'tick is a no-op while a push is outstanding');
    ok($c->has_pending, 'work is still queued');
};

subtest 'a change during flight is re-pushed' => sub {
    my ($c, $ua) = make();
    $c->mark_dirty('mode');
    my $seq = $c->{seq};
    $c->tick;
    $c->mark_dirty('mode');    # lands mid-flight
    settle();
    isnt($c->{seq}, $seq, 'sequence advanced');
    ok($c->has_pending, 'field re-marked so the newer value gets sent');
    is($c->{inflight}, 0, 'inflight cleared');
};

subtest 'cloud failure never throws and keeps the work queued' => sub {
    my ($c, $ua) = make();
    $ua->{fail} = 1;
    $c->mark_dirty('mode');
    my $ok = eval { $c->tick; settle(); 1 };
    ok($ok, 'tick did not propagate the failure') or diag($@);
    ok($c->has_pending, 'still queued for retry');
    is($c->{inflight}, 0, 'inflight cleared after failure');
};

subtest 'dryrun sends nothing' => sub {
    my ($c, $ua) = make(carrier_dryrun => 1);
    $c->mark_dirty('mode');
    $c->tick;
    settle();
    is(scalar @{ $ua->posts }, 0, 'no requests issued in dryrun');
};

subtest 'wholeHouse hold is skipped rather than fatal' => sub {
    my ($c) = make();
    my @m = $c->_mutations_for('zone_wholeHouse_hold');
    is(scalar @m, 0, 'no mutation, no exception');
};

subtest 'whole-document save is diffed into dirty keys' => sub {
    # This is the path the web UI actually uses: POST /systems/infinitude
    # saves the entire document rather than calling the domain methods.
    my ($c) = make();

    is($c->mark_from_diff($FIXTURE, $FIXTURE), 0, 'identical save marks nothing');
    ok(!$c->has_pending, 'nothing queued for an unchanged save');

    my $mode_changed = $FIXTURE;
    $mode_changed =~ s{<config><mode>auto</mode>}{<config><mode>cool</mode>};
    isnt($mode_changed, $FIXTURE, 'fixture was actually modified');
    ok($c->mark_from_diff($FIXTURE, $mode_changed), 'mode change detected');
    ok($c->has_pending, 'queued for push');

    my ($c2) = make();
    my $sp_changed = $FIXTURE;
    $sp_changed =~ s{(<activity id="manual"><htsp>)([\d.]+)}{$1 . ($2 + 3)}se;
    isnt($sp_changed, $FIXTURE, 'a manual setpoint was modified');
    ok($c2->mark_from_diff($FIXTURE, $sp_changed), 'setpoint change detected');
    ok((grep { /_setpoint$/ } keys %{ $c2->{dirty} }), 'marked a zone setpoint key')
        or diag('dirty: ' . join(',', sort keys %{ $c2->{dirty} }));

    my ($c3) = make();
    is($c3->mark_from_diff($FIXTURE, 'not xml at all <'), undef,
        'a malformed save is ignored rather than fatal');
};

subtest 'config_digest normalises Carrier float formatting' => sub {
    my $a = Infinitude::Carrier->config_digest('<config><clsp>78.0</clsp></config>');
    my $b = Infinitude::Carrier->config_digest('<config><clsp>78</clsp></config>');
    my $d = Infinitude::Carrier->config_digest('<config><clsp>79</clsp></config>');
    ok($a, 'digest produced');
    is($a, $b, '78.0 and 78 hash identically');
    isnt($a, $d, 'a genuine difference still differs');
    is(Infinitude::Carrier->config_digest(undef), '', 'undef is tolerated');
};

subtest 'a 4xx is final: logged with its body, dropped, never re-sent' => sub {
    my ($c, $ua) = make();
    my $log = MockLog->new;
    $c->{log} = $log;
    $ua->{status} = { updateInfinityZoneActivity =>
        [ 400, '{"message":"htsp must be below clsp by the deadband"}' ] };
    $c->mark_dirty($_) for qw/mode zone_1_hold zone_1_setpoint zone_2_hold/;
    $c->tick;
    settle();

    my @sent = map { $_->{query} =~ /mutation (\w+)/ } @{ $ua->mutations };
    is(scalar(grep { $_ eq 'updateInfinityZoneActivity' } @sent), 1,
        'the refused mutation was tried once');
    my ($line) = grep { /refused/ } @{ $log->errors };
    like($line, qr/HTTP 400/, 'status logged');
    like($line, qr/deadband/, 'Carrier\'s reason logged');
    like($line, qr/zone_1_setpoint/, 'the key is named');
    ok(!$c->{dirty}{zone_1_setpoint}, 'refused key dropped');
    ok(!$c->{dirty}{mode} && !$c->{dirty}{zone_1_hold}, 'accepted keys not re-sent');
    ok($c->{dirty}{zone_2_hold}, 'the key that never ran is still queued');
    ok(!$c->{retry_at}, 'a refusal is not an outage: no backoff');

    # The rest goes on the next tick, and the refused one never again.
    $ua->{posts} = [];
    $c->tick;
    settle();
    @sent = map { $_->{query} =~ /mutation (\w+)/ } @{ $ua->mutations };
    is_deeply(\@sent, ['updateInfinityZoneConfig'], 'only the unsent key went');
    ok(!$c->has_pending, 'queue empty, so pulls are accepted again');
};

subtest 'a 5xx backs off, doubling, and success resets it' => sub {
    my ($c, $ua) = make(carrier_min_interval => 0);
    $c->{log} = MockLog->new;
    $ua->{status} = { updateInfinityConfig => [ 503, 'busy' ] };
    $c->mark_dirty('mode');

    $c->tick; settle();
    is($c->{failures}, 1, 'one failure counted');
    my $first = $c->{retry_at} - time;
    ok($first > 0 && $first <= 10, "first wait is the base ($first s)");
    ok($c->{dirty}{mode}, 'still queued');

    $ua->{posts} = [];
    $c->tick; settle();
    is(scalar @{ $ua->mutations }, 0, 'nothing sent while backing off');

    $c->{retry_at} = 0;    # time passes
    $c->tick; settle();
    my $second = $c->{retry_at} - time;
    ok($second > $first, "second wait is longer ($second s)");

    $c->{failures} = 40;   # far past the cap
    $c->{retry_at} = 0;
    $c->tick; settle();
    ok($c->{retry_at} - time <= $Infinitude::Carrier::BACKOFF_CAP, 'capped');

    delete $ua->{status};
    $c->{retry_at} = 0;
    $c->tick; settle();
    ok(!$c->{failures} && !$c->{retry_at} && !$c->{failing_since}, 'success resets');
    ok(!$c->has_pending, 'nothing left queued');
};

subtest 'a long-failing queue stops holding off pulls' => sub {
    my ($c, $ua) = make();
    $c->{log} = MockLog->new;
    $ua->{status} = { updateInfinityConfig => [ 503, '' ] };
    $c->mark_dirty('mode');
    $c->tick; settle();
    ok($c->has_pending, 'pending while the outage is young');
    $c->{failing_since} = time - $Infinitude::Carrier::GIVE_WAY_AFTER - 1;
    ok(!$c->has_pending, 'gives way once it has failed long enough');
    ok($c->{dirty}{mode}, 'but the work is still queued for when Carrier returns');
};

subtest 'a 401 is retried, with a fresh login' => sub {
    my ($c, $ua) = make();
    $c->{log} = MockLog->new;
    $ua->{status} = { updateInfinityConfig => [ 401, '' ] };
    $c->mark_dirty('mode');
    $c->tick; settle();
    ok($c->{dirty}{mode}, 'requeued, not dropped');
    ok(!$c->{token}, 'token discarded so the next attempt logs in');
};

# --- indefinite holds: an empty otmr, never the string "forever" ------------
#
# MQTT `preset/cmd hold` used to store <otmr>forever</otmr> and push
# otmr:"forever" to Carrier. Every captured thermostat config encodes an
# indefinite hold as <otmr/>, and at Bouldery every MQTT hold reverted to
# Carrier's old values 2-19 min later (0 of 7 held, 2026-11-25..28).

use Infinitude;
use XML::Simple::Minded;

sub zone1 {
    my $store = shift;
    return XML::Simple::Minded->new($store->get('systems.xml'))
        ->system->config->zones->zone->[0];
}

sub set_zone1_otmr {
    my ($store, $otmr) = @_;
    my $xml = XML::Simple::Minded->new($store->get('systems.xml'));
    my $zone = $xml->system->config->zones->zone->[0];
    $zone->hold(['on']);
    $zone->holdActivity(['manual']);
    $zone->otmr([$otmr]);
    $store->set('systems.xml', "$xml");
}

subtest 'a "forever" hold is stored and pushed as an empty otmr' => sub {
    my ($c, $ua, $store) = make();
    my $inf = Infinitude->new(store => $store, carrier => $c);
    $inf->set_zone_hold(1, 'on', 'manual', 'forever');

    my $zone = zone1($store);
    is(Infinitude::Carrier::_v($zone->hold), 'on', 'hold on');
    is(Infinitude::Carrier::_v($zone->holdActivity), 'manual', 'manual activity');
    is(Infinitude::Carrier::_v($zone->otmr), '', 'otmr empty');
    unlike($store->get('systems.xml'), qr{<otmr>forever</otmr>}i,
        'the literal string never reaches systems.xml');

    ok($c->{dirty}{zone_1_hold}, 'queued for Carrier');
    my ($m) = $c->_mutations_for('zone_1_hold');
    is($m->[0], 'updateInfinityZoneConfig', 'zone config mutation');
    ok(exists $m->[1]{otmr} && !defined $m->[1]{otmr}, 'otmr pushed as null');
};

subtest 'a timed hold keeps its time' => sub {
    my ($c, $ua, $store) = make();
    my $inf = Infinitude->new(store => $store, carrier => $c);
    $inf->set_zone_hold(1, 'on', 'manual', '15:45');
    my ($m) = $c->_mutations_for('zone_1_hold');
    is($m->[1]{otmr}, '15:45', 'a real expiry is untouched');
};

subtest 'a stored "forever" is repaired on startup and re-queued' => sub {
    my ($c, $ua, $store) = make();
    set_zone1_otmr($store, 'forever');
    like($store->get('systems.xml'), qr{<otmr>forever</otmr>}, 'seeded the bad value');

    my $inf = Infinitude->new(store => $store, carrier => $c);
    is_deeply([ $inf->repair_forever_holds ], ['1'], 'zone 1 repaired');
    is(Infinitude::Carrier::_v(zone1($store)->otmr), '', 'otmr now empty');
    is(Infinitude::Carrier::_v(zone1($store)->hold), 'on', 'still held');
    ok($c->{dirty}{zone_1_hold}, 'repaired hold queued for Carrier');
    is_deeply([ $inf->repair_forever_holds ], [], 'idempotent');
};

subtest 'repair leaves timed holds alone' => sub {
    my ($c, $ua, $store) = make();
    set_zone1_otmr($store, '15:45');
    my $inf = Infinitude->new(store => $store, carrier => $c);
    is_deeply([ $inf->repair_forever_holds ], [], 'nothing to repair');
    is(Infinitude::Carrier::_v(zone1($store)->otmr), '15:45', 'expiry kept');
    ok(!$c->{dirty}{zone_1_hold}, 'nothing queued');
};

done_testing();
