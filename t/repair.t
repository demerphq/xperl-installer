use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Archive::Tar;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use IO::Compress::Gzip qw(gzip $GzipError);
use JSON::PP;
use Test::More;
use TOML::Tiny;

my $root = abs_path(tempdir(CLEANUP => 1,
                   DIR => $ENV{XPERL_TEST_TMPDIR} // File::Spec->tmpdir));

# Fixture agents must not compete with a real installer's per-user repair
# lock or rate file. Child interpreters keep both under their home directory.
local @ENV{qw(TMPDIR TEMP TMP)} = ($root) x 3;
local $ENV{HOME} = File::Spec->catdir($root, 'home');

my $mirror = File::Spec->catdir($root, 'mirror');
my $cache = File::Spec->catdir($root, 'cache');
my $prefix = File::Spec->catdir($root, 'prefix');
my $registry = File::Spec->catdir($root, 'registry');
my $modules = File::Spec->catdir($mirror, 'modules');
my $releases = File::Spec->catdir($mirror, qw(authors id E EX EXAMPLE));
make_path($modules, $releases, $registry);

my $index = <<'INDEX';
File: 02packages.details.txt

Example::Fixable 1.00 E/EX/EXAMPLE/Example-Fixable-1.00.tar.gz
Example::Unfixable 1.00 E/EX/EXAMPLE/Example-Unfixable-1.00.tar.gz
Example::Slow 1.00 E/EX/EXAMPLE/Example-Slow-1.00.tar.gz
Example::NeedsLibrary 1.00 E/EX/EXAMPLE/Example-NeedsLibrary-1.00.tar.gz
Example::Unknown 1.00 E/EX/EXAMPLE/Example-Unknown-1.00.tar.gz
Example::NeedsPerl 1.00 E/EX/EXAMPLE/Example-NeedsPerl-1.00.tar.gz
Example::Extra 1.00 E/EX/EXAMPLE/Example-Extra-1.00.tar.gz
INDEX
gzip \$index => File::Spec->catfile($modules, '02packages.details.txt.gz')
    or die $GzipError;

for my $name (qw(Fixable Unfixable Slow NeedsLibrary Unknown NeedsPerl Extra)) {
    my $dist = "Example-$name-1.00";
    my $tar = Archive::Tar->new;
    $tar->add_data("$dist/Makefile.PL",
        "use ExtUtils::MakeMaker;\nWriteMakefile(NAME => 'Example::$name', VERSION => '1.00');\n");
    $tar->add_data("$dist/lib/Example/$name.pm",
        "package Example::$name;\nour \$VERSION = '1.00';\nsub value { 0 }\n1;\n");
    my $test = $name eq 'NeedsLibrary'
        ? "use Test::More tests => 1; ok(-f \$ENV{XPERL_TEST_LIBRARY_READY}, 'native library is available');\n"
        : $name eq 'NeedsPerl'
        ? "use Test::More tests => 1; use Example::Extra; pass('Perl prerequisite is available');\n"
        : $name eq 'Extra'
        ? "use Test::More tests => 1; pass('CPAN prerequisite builds');\n"
        : "use Test::More tests => 1; use Example::$name; is(Example::${name}::value(), 42);\n";
    $tar->add_data("$dist/t/basic.t", $test);
    if ($name eq 'Fixable') {
        $tar->add_data("$dist/META.json", JSON::PP->new->encode({
            'meta-spec' => { version => 2 },
            name => 'Example-Fixable', version => '1.00',
            abstract => 'Repair fixture', author => ['Example'],
            license => ['perl_5'], release_status => 'stable',
            dynamic_config => JSON::PP::false, generated_by => 'fixture',
            resources => {
                repository => { type => 'git',
                    url => 'https://example.org/Example-Fixable.git' },
                bugtracker => { web => 'https://example.org/issues' },
            },
        }));
    }
    if ($name eq 'Fixable' || $name eq 'Unfixable') {
        $tar->add_data("$dist/lib/Example/placeholder", '');
    }
    $tar->write(File::Spec->catfile($releases, "$dist.tar.gz"), 1);
}

my $agent = File::Spec->catfile($root, 'repair-agent');
open my $agent_file, '>', $agent or die $!;
print {$agent_file} "#!$^X\n";
print {$agent_file} <<'AGENT';
use strict;
use warnings;
use JSON::PP;
use File::Spec;
my $request_path = shift @ARGV;
open my $request_file, '<', $request_path or die $!;
my $request = JSON::PP->new->decode(do { local $/; <$request_file> });
open my $marker, '>', $ENV{XPERL_REPAIR_MARKER} or die $!;
print {$marker} JSON::PP->new->encode($request);
close $marker or die $!;

# Agent notes may name the host interpreter, but must not enter a patch or
# make a source-free response look like progress.
for my $suffix (qw(txt json)) {
    my $path = File::Spec->catfile($request->{source},
                                  ".xperl-repair-1-notes.$suffix");
    open my $notes, '>', $path or die $!;
    print {$notes} "Local interpreter: $request->{xperl}\n";
    close $notes or die $!;
}

# Research is independent of whether the outcome is a fix or a handoff.
if ($request->{module} =~ /Example::(?:Fixable|Unfixable|Unknown)\z/) {
    open my $research, '>', $request->{upstream_research_path} or die $!;
    print {$research} JSON::PP->new->encode({
        schema => 1, status => 'checked',
        summary => "Related report; local source is $request->{source}",
        references => [{ url => 'https://example.org/issues/42' }],
    });
    close $research or die $!;
}
# Build cleanup can remove a packaged empty directory placeholder. Neither
# that removal nor a new empty file can become a unified text patch.
if ($request->{module} =~ /Example::(?:Fixable|Unfixable)\z/) {
    unlink File::Spec->catfile($request->{source}, qw(lib Example placeholder))
        or die $!;
    open my $empty, '>', File::Spec->catfile($request->{source}, qw(lib Example Empty.pm))
        or die $!;
    close $empty or die $!;
}
exit 0 if $request->{module} eq 'Example::Unfixable';
if ($request->{module} eq 'Example::Slow') { sleep 3; exit 0 }
if ($request->{module} eq 'Example::NeedsLibrary') {
    open my $out, '>', $request->{response_path} or die $!;
    print {$out} JSON::PP->new->encode({
        schema => 1, status => 'needs_user_action',
        action => {
            kind => 'system_dependency',
            message => 'Install the example native library',
            install_hint => 'sudo apt install libexample-dev',
        },
    });
    close $out or die $!;
    exit 0;
}
if ($request->{module} eq 'Example::Unknown') {
    open my $out, '>', $request->{response_path} or die $!;
    print {$out} JSON::PP->new->encode({
        schema => 1, status => 'needs_user_action',
        action => {
            kind => 'manual_step',
            message => 'I cannot identify the test failure; inspect the test log',
        },
    });
    close $out or die $!;
    exit 0;
}
if ($request->{module} eq 'Example::NeedsPerl') {
    open my $out, '>', $request->{response_path} or die $!;
    print {$out} JSON::PP->new->encode({
        schema => 1, status => 'needs_cpan_dependency',
        module => 'Example::Extra',
    });
    close $out or die $!;
    exit 0;
}
my $module = File::Spec->catfile($request->{source},
                                qw(lib Example Fixable.pm));
open my $source, '<', $module or die $!;
my $body = do { local $/; <$source> };
close $source or die $!;
$body =~ s/sub value \{ 0 \}/sub value { 42 }/
    or die "expected source not found\n";
open my $output, '>', $module or die $!;
print {$output} $body;
close $output or die $!;
# Make cannot tell a repair from the first build when both land in the
# same timestamp unit (one second for GNU make 3.81). Backdating the edit
# and post-dating the first build's marker makes that case deterministic.
utime 1_000_000_000, 1_000_000_000, $module or die $!;
my $marker_file = File::Spec->catfile($request->{source}, 'pm_to_blib');
utime time + 3600, time + 3600, $marker_file if -e $marker_file;
my $added = File::Spec->catfile($request->{source},
                                qw(lib Example Added.pm));
open my $extra, '>', $added or die $!;
print {$extra} "package Example::Added;\n1;\n";
close $extra or die $!;
my $object = File::Spec->catfile($request->{source}, 'Attribute.o');
open my $built, '>:raw', $object or die $!;
print {$built} "\0compiled object\0";
close $built or die $!;
my $scratch = File::Spec->catfile($request->{source}, 'tmp2');
open my $temporary, '>', $scratch or die $!;
print {$temporary} "test scratch output\n";
close $temporary or die $!;
AGENT
close $agent_file or die $!;
chmod 0755, $agent or die $!;

my $config_path = File::Spec->catfile($root, 'installer.toml');
open my $config_file, '>:raw', $config_path or die $!;
print {$config_file} TOML::Tiny->new->encode({
    schema => 1,
    install => { mirror => $mirror, cache => $cache, prefix => $prefix },
    agents => { fixture => { command => $agent, attempts => 1,
                             interval => 0 } },
});
close $config_file or die $!;

# Start with an existing fix so the agent must extend the complete patch.
my $existing_dir = File::Spec->catdir($registry, 'distributions', 'Example-Fixable');
my $existing_patches = File::Spec->catdir($existing_dir, 'patches');
make_path($existing_patches);
my $existing_text = <<'PATCH';
--- a/Makefile.PL
+++ b/Makefile.PL
@@ -1,2 +1,3 @@
 use ExtUtils::MakeMaker;
+# Existing fix
 WriteMakefile(NAME => 'Example::Fixable', VERSION => '1.00');
PATCH
my $existing_path = File::Spec->catfile($existing_patches, 'existing.patch');
open my $existing_file, '>:raw', $existing_path or die $!;
print {$existing_file} $existing_text;
close $existing_file or die $!;
my $older_text = "--- a/old\n+++ b/old\n@@ -1 +1 @@\n-old\n+fixed\n";
open my $older_file, '>:raw', File::Spec->catfile($existing_patches, 'older.patch')
    or die $!;
print {$older_file} $older_text;
close $older_file or die $!;
my $archive = File::Spec->catfile($releases, 'Example-Fixable-1.00.tar.gz');
open my $archive_file, '<:raw', $archive or die $!;
my $archive_sha = Digest::SHA->new(256)->addfile($archive_file)->hexdigest;
close $archive_file or die $!;
my $existing_index = {
    schema => 1, distribution => 'Example-Fixable', releases => [{
        version => '1.00', cpan_path => 'E/EX/EXAMPLE/Example-Fixable-1.00.tar.gz',
        source_sha256 => $archive_sha, patch_sets => [{
            id => 'existing', xperl => { min_inclusive => "$^V", max_exclusive => 'v99.0.0' },
            patches => [{ path => 'patches/existing.patch', sha256 => sha256_hex($existing_text) }],
        }],
    }],
};
push @{$existing_index->{releases}}, {
    version => '0.90', cpan_path => 'E/EX/EXAMPLE/Example-Fixable-0.90.tar.gz',
    source_sha256 => 'b' x 64, patch_sets => [{
        id => 'older', xperl => { min_inclusive => "$^V", max_exclusive => 'v99.0.0' },
        patches => [{ path => 'patches/older.patch', sha256 => sha256_hex($older_text) }],
    }],
};
open my $index_file, '>', File::Spec->catfile($existing_dir, 'index.json') or die $!;
print {$index_file} JSON::PP->new->encode($existing_index);
close $index_file or die $!;

local $ENV{XPERL_REPAIR_MARKER} = File::Spec->catfile($root, 'request.json');
my $script = File::Spec->catfile($FindBin::Bin, '..', 'bin', 'xperl-install');
open my $pipe, '-|', $^X, $script, 'install', '--config', $config_path,
    '--agent', 'fixture', '--registry', $registry, 'Example::Fixable' or die $!;
my $output = do { local $/; <$pipe> };
ok(close $pipe, 'repair completed');
my $result = eval { JSON::PP->new->decode($output) };
ok($result && $result->{status} eq 'installed', 'repaired module installed');
my $receipt_path = $result->{receipts}[0];
open my $receipt_file, '<', $receipt_path or die $!;
my $receipt = JSON::PP->new->decode(do { local $/; <$receipt_file> });
is_deeply([map { $_->{name} } @{$receipt->{phases}}],
          [qw(patch configure build test repair configure build test proposal-check install)],
          'installer reran all checks after repair');
my $proposal = $receipt->{proposal};
ok($proposal && -f $proposal->{path}, 'reviewable patch was written');
is_deeply($proposal->{omitted_empty_files},
          ['lib/Example/Empty.pm', 'lib/Example/placeholder'],
          'receipt reports empty-file presence changes omitted from text patches');
is($receipt->{registration}{status}, 'registered',
   'successful repair entered the configured registry');
ok(-f $receipt->{registration}{index}
   && -f $receipt->{registration}{evidence},
   'registry keeps the release index and portable test evidence');
open my $patch_file, '<:raw', $proposal->{path} or die $!;
my $patch = do { local $/; <$patch_file> };
is(sha256_hex($patch), $proposal->{sha256}, 'receipt records patch digest');
like($patch, qr/\+sub value \{ 42 \}/, 'patch contains source repair');
like($patch, qr/\+# Existing fix/, 'consolidated patch retains the existing fix');
like($patch, qr/^\+\+\+ b\/lib\/Example\/Added\.pm$/m,
     'patch contains agent-added source file');
unlike($patch, qr/^\+\+\+ b\/(?:Makefile$|blib\/)/m,
       'patch excludes generated build products');
unlike($patch, qr/Attribute\.o/, 'patch excludes an agent-built object file');
unlike($patch, qr/tmp2/, 'patch excludes a test scratch file');
unlike($patch, qr/\.xperl-repair-/, 'patch excludes repair research files');
unlike($patch, qr{lib/Example/(?:Empty\.pm|placeholder)},
       'empty placeholders do not discard or corrupt the source repair');
is($receipt->{upstream_research}[0]{status}, 'checked',
   'receipt retains the agent upstream check');
open my $evidence_file, '<', $receipt->{registration}{evidence} or die $!;
my $evidence = JSON::PP->new->decode(do { local $/; <$evidence_file> });
close $evidence_file or die $!;
is_deeply($evidence->{upstream_research}, [{
    status => 'checked', references => [{ url => 'https://example.org/issues/42' }],
}], 'registry evidence preserves upstream links without local explanations');
open my $request_file, '<', $ENV{XPERL_REPAIR_MARKER} or die $!;
my $request = JSON::PP->new->decode(do { local $/; <$request_file> });
is($request->{failed_phase}, 'test', 'agent received failed phase');
open my $guide_file, '<:raw', $request->{migration_guide}{path} or die $!;
my $guide = do { local $/; <$guide_file> };
close $guide_file or die $!;
is(sha256_hex($guide), $request->{migration_guide}{sha256},
   'repair request identifies the exact retained migration guide');
unlike($request->{migration_guide}{path}, qr/\A\Q$request->{source}\E\//,
       'installer guidance stays outside the distribution source');
like($guide, qr/PerlIO_define_nbio_layer/,
     'custom repair commands receive the IO layer migration contract');
is($request->{upstream}{repository}{url},
   'https://example.org/Example-Fixable.git',
   'agent receives the upstream repository from release metadata');
is($request->{upstream}{bugtracker}{web}, 'https://example.org/issues',
   'agent receives the upstream bug tracker');
like($request->{upstream_research_path}, qr/\A\Q$request->{source}\E\//,
     'research report stays inside the writable source directory');
like($request->{platform}{build_id}, qr/\A[0-9a-f]{64}\z/,
     'agent received the interpreter build identity');
is($request->{applied_patches}[0]{sha256}, sha256_hex($existing_text),
   'agent received the existing patch digest');
open my $copied_patch, '<:raw', $request->{applied_patches}[0]{path} or die $!;
is(do { local $/; <$copied_patch> }, $existing_text,
   'agent received a copy of the existing patch');
close $copied_patch or die $!;
my ($older_context) = grep { $_->{version} eq '0.90' }
    @{$request->{known_patches}};
ok($older_context, 'agent received a patch from an earlier release');
open my $copied_older, '<:raw', $older_context->{path} or die $!;
is(do { local $/; <$copied_older> }, $older_text,
   'earlier-release patch is copied into the work directory');
close $copied_older or die $!;
is($request->{registry}, $registry, 'agent received the registry location');
like($request->{guidance}, qr/not making progress.*manual_step/,
     'agent receives guidance to hand an unproductive repair to a human');
ok(-f $request->{failed_log}, 'agent received persistent test log');
like($request->{response_path}, qr/\A\Q$request->{source}\E\//,
     'agent response stays inside its writable source directory');
ok(-f File::Spec->catfile($request->{source}, '.xperl-repair-1-notes.txt')
   && -f File::Spec->catfile($request->{source}, '.xperl-repair-1-notes.json'),
   'agent notes survive the rebuild locally without entering the patch');
ok(-f File::Spec->catfile($prefix, qw(lib perl5 Example Fixable.pm)),
   'repaired module installed in prefix');

open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--registry', $registry,
    '--prefix', File::Spec->catdir($root, 'replay-prefix'),
    'Example::Fixable' or die $!;
my $replay_output = do { local $/; <$pipe> };
ok(close $pipe, 'registered patch installs from the original release');
my $replay = JSON::PP->new->decode($replay_output);
is($replay->{status}, 'installed',
   'registry replay needs no repair agent');

open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--prefix', $prefix, '--repair-command', $agent,
    '--repair-attempts', '2', '--repair-interval', '0',
    'Example::Unfixable' or die $!;
my $failure = do { local $/; <$pipe> };
ok(!close $pipe, 'repair stops when the agent leaves source unchanged');
like($failure, qr/repair made no source changes/,
     'the failure explains why another repair was not attempted');
my ($unfixed_receipt) = $failure =~ /"receipt"\s*:\s*"([^"]+)"/;
ok(defined $unfixed_receipt && -f $unfixed_receipt,
   'the unchanged repair has a receipt');
if ($unfixed_receipt) {
    my $unfixed = JSON::PP->new->decode(do {
        open my $input, '<', $unfixed_receipt or die $!;
        local $/; <$input>;
    });
    is(scalar(grep { $_->{name} eq 'repair' } @{$unfixed->{phases}}), 1,
       'the no-change result uses one repair call');
    ok($unfixed->{phases}[-1]{unchanged},
       'the receipt marks the repair as unchanged');
    is($unfixed->{upstream_research}[0]{status}, 'checked',
       'research alone is retained but does not count as a source repair');
}
ok(!-f File::Spec->catfile($prefix, qw(lib perl5 Example Unfixable.pm)),
   'unrepaired module was not installed');

# A missing host dependency is a user action, not a source repair. The
# saved install request lets a later run retry it after the dependency arrives.
my $action_work = File::Spec->catdir($root, 'action-work');
my $ready = File::Spec->catfile($root, 'native-library-ready');
local $ENV{XPERL_TEST_LIBRARY_READY} = $ready;
open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--prefix', $prefix, '--workdir', $action_work,
    '--repair-command', $agent, '--repair-interval', '0',
    'Example::NeedsLibrary' or die $!;
my $action_output = do { local $/; <$pipe> };
ok(!close $pipe, 'missing native library prevents installation');
my $action_result = JSON::PP->new->decode($action_output);
is($action_result->{user_actions}[0]{kind}, 'system_dependency',
   'the result classifies the host dependency');
is($action_result->{user_actions}[0]{install_hint},
   'sudo apt install libexample-dev', 'the result includes an install hint');
is($action_result->{resume}{workdir}, $action_work,
   'the result points to the saved install session');
my $action_receipt = $action_result->{nodes}[0]{receipt};
my $action_record = JSON::PP->new->decode(do {
    open my $input, '<', $action_receipt or die $!;
    local $/; <$input>;
});
is($action_record->{user_action}{message},
   'Install the example native library', 'receipt preserves the diagnosis');
is(scalar(grep { $_->{name} eq 'repair' } @{$action_record->{phases}}), 1,
   'the installer does not retry a missing host dependency');

# An agent can admit uncertainty without making another source edit. The
# scheduler records the handoff and keeps an unrelated release moving.
open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--prefix', File::Spec->catdir($root, 'unknown-prefix'),
    '--workdir', File::Spec->catdir($root, 'unknown-work'),
    '--repair-command', $agent, '--repair-interval', '0',
    'Example::Unknown', 'Example::Extra' or die $!;
my $unknown_output = do { local $/; <$pipe> };
ok(!close $pipe, 'unattended run reports an uncertain repair');
my $unknown_result = JSON::PP->new->decode($unknown_output);
is($unknown_result->{user_actions}[0]{kind}, 'manual_step',
   'uncertain repair reaches the human action queue');
like($unknown_result->{user_actions}[0]{message}, qr/inspect the test log/,
     'the handoff keeps the agent diagnosis');
my ($extra_result) = grep { $_->{module} eq 'Example::Extra' }
                     @{$unknown_result->{modules}};
is($extra_result->{status}, 'installed',
   'independent release installs while a repair needs human help');

open my $native_library, '>', $ready or die $!;
close $native_library or die $!;
open $pipe, '-|', $^X, $script, 'install', '--resume',
    '--workdir', $action_work or die $!;
my $resumed_output = do { local $/; <$pipe> };
ok(close $pipe, 'the saved request succeeds after the dependency arrives');
my $resumed = JSON::PP->new->decode($resumed_output);
is($resumed->{status}, 'installed', 'resume installs the distribution');
is_deeply($resumed->{user_actions}, [],
          'the resolved dependency leaves no pending action');

# An undeclared CPAN prerequisite returns to the build graph. The scheduler
# installs it and retries the release without asking the user to intervene.
open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--prefix', File::Spec->catdir($root, 'perl-prefix'),
    '--workdir', File::Spec->catdir($root, 'perl-work'),
    '--repair-command', $agent, '--repair-interval', '0',
    'Example::NeedsPerl' or die $!;
my $perl_output = do { local $/; <$pipe> };
ok(close $pipe, 'undeclared CPAN dependency was installed');
my $perl_result = JSON::PP->new->decode($perl_output);
is($perl_result->{status}, 'installed',
   'the original release succeeds after its prerequisite');
my ($extra_node) = grep { $_->{cpan_path} =~ /Example-Extra/ }
                   @{$perl_result->{nodes}};
is($extra_node->{status}, 'installed',
   'the missing CPAN release joined the build graph');
is_deeply($perl_result->{user_actions}, [],
          'a CPAN dependency needs no user action');

SKIP: {
    skip 'an interactive terminal is needed to test the action shell', 3
        unless -t STDIN && -t STDERR;

    unlink $ready or die $!;
    my $shell = File::Spec->catfile($root, 'install-dependency-shell');
    open my $shell_file, '>', $shell or die $!;
    print {$shell_file} "#!$^X\n";
    print {$shell_file} 'open my $out, q(>), $ENV{XPERL_TEST_LIBRARY_READY} or die $!; close $out or die $!;', "\n";
    close $shell_file or die $!;
    chmod 0755, $shell or die $!;

    local $ENV{SHELL} = $shell;
    open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
        '--cache', $cache, '--prefix', File::Spec->catdir($root, 'shell-prefix'),
        '--workdir', File::Spec->catdir($root, 'shell-work'),
        '--repair-command', $agent, '--repair-interval', '0',
        '--action-shell', 'Example::NeedsLibrary' or die $!;
    my $shell_output = do { local $/; <$pipe> };
    ok(close $pipe, 'the action shell retries the failed release');
    ok(-f $ready, 'the shell ran before the retry');
    my $shell_result = JSON::PP->new->decode($shell_output);
    is($shell_result->{status}, 'installed',
       'the retry succeeds after the shell exits');
}

open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
    '--cache', $cache, '--prefix', $prefix, '--repair-command', $agent,
    '--repair-attempts', '1', '--repair-timeout', '1',
    '--repair-interval', '0', 'Example::Slow'
    or die $!;
my $timeout = do { local $/; <$pipe> };
ok(!close $pipe, 'slow repair command times out');
ok(!-f File::Spec->catfile($prefix, qw(lib perl5 Example Slow.pm)),
   'timed-out repair did not install module');

# Exercise the provider adapters through the real scheduler. The fake CLI
# records its arguments, then delegates to the fixture repair implementation.
# No provider account or paid call is involved in these tests.
my $fake_cli = File::Spec->catfile($root, 'provider cli');
open my $fake_file, '>', $fake_cli or die $!;
print {$fake_file} "#!$^X\n";
print {$fake_file} <<'PROVIDER';
use strict;
use warnings;
use Cwd qw(getcwd);
use JSON::PP;
open my $out, '>', $ENV{XPERL_TEST_PROVIDER_ARGS} or die $!;
print {$out} JSON::PP->new->encode({ args => \@ARGV, cwd => getcwd() });
close $out or die $!;
my ($path) = $ARGV[-1] =~ /request at\n(".*")\./;
die 'missing request in shared prompt' unless defined $path;
my $request = JSON::PP->new->allow_nonref->decode($path);
exec { $^X } $^X, $ENV{XPERL_TEST_CUSTOM_AGENT}, $request or die $!;
PROVIDER
close $fake_file or die $!;
chmod 0755, $fake_cli or die $!;

local $ENV{XPERL_TEST_CUSTOM_AGENT} = $agent;
local $ENV{XPERL_TEST_PROVIDER_ARGS} = File::Spec->catfile($root, 'provider.json');
for my $provider (qw(codex claude)) {
    my $profile_path = File::Spec->catfile($root, "$provider.toml");
    open my $profile_file, '>', $profile_path or die $!;
    print {$profile_file} "schema = 1\n[agents.$provider]\n",
        "executable = '$fake_cli'\nmodel = 'fixture-model'\neffort = 'high'\n";
    close $profile_file or die $!;
    my $provider_work = File::Spec->catdir($root, "$provider-work");
    open $pipe, '-|', $^X, $script, 'install', '--config', $profile_path,
        '--agent', $provider, '--mirror', $mirror, '--cache', $cache,
        '--prefix', File::Spec->catdir($root, "$provider-prefix"),
        '--workdir', $provider_work, '--registry', $registry,
        '--repair-interval', '0', 'Example::Unfixable' or die $!;
    # Unfixable deliberately leaves source unchanged, exercising the common
    # no-progress guard with the provider command rather than a wrapper.
    my $provider_output = do { local $/; <$pipe> };
    ok(!close $pipe, "$provider stops after a source-free repair");
    like($provider_output, qr/repair made no source changes/,
         "$provider uses the installer's no-progress guard");
    open my $args_file, '<', $ENV{XPERL_TEST_PROVIDER_ARGS} or die $!;
    my $invocation = JSON::PP->new->decode(do { local $/; <$args_file> });
    close $args_file or die $!;
    ok(grep($_ eq 'fixture-model', @{$invocation->{args}}),
       "$provider uses the configured model");

    # A separate pristine prefix and registry force a genuine repair, then
    # demonstrate that its registered patch installs without an agent.
    my $provider_registry = File::Spec->catdir($root, "$provider-registry");
    make_path($provider_registry);
    open $pipe, '-|', $^X, $script, 'install', '--config', $profile_path,
        '--agent', $provider, '--mirror', $mirror, '--cache', $cache,
        '--prefix', File::Spec->catdir($root, "$provider-fixed-prefix"),
        '--workdir', File::Spec->catdir($root, "$provider-fixed-work"),
        '--registry', $provider_registry, '--repair-interval', '0',
        'Example::Fixable' or die $!;
    my $fixed_output = do { local $/; <$pipe> };
    ok(close $pipe, "$provider repairs, tests and installs through the CLI");
    my $fixed = JSON::PP->new->decode($fixed_output);
    is($fixed->{status}, 'installed', "$provider repair succeeds");
    open my $saved_request, '<', $ENV{XPERL_REPAIR_MARKER} or die $!;
    my $provider_request = JSON::PP->new->decode(do { local $/; <$saved_request> });
    close $saved_request or die $!;
    is($provider_request->{agent}{provider}, $provider,
       'the saved request identifies the selected adapter');
    is($provider_request->{agent}{model}, 'fixture-model',
       'the saved request identifies the model');

    open $pipe, '-|', $^X, $script, 'install', '--mirror', $mirror,
        '--cache', $cache, '--registry', $provider_registry,
        '--prefix', File::Spec->catdir($root, "$provider-replay-prefix"),
        'Example::Fixable' or die $!;
    my $replayed_output = do { local $/; <$pipe> };
    ok(close $pipe, "$provider repair is registered and replays without AI");
    is(JSON::PP->new->decode($replayed_output)->{status}, 'installed',
       'a fresh installation uses the reusable patch');

    # Resuming uses the saved adapter and model even without the TOML file.
    open $pipe, '-|', $^X, $script, 'install', '--resume', '--workdir',
        File::Spec->catdir($root, "$provider-fixed-work") or die $!;
    my $resumed_output = do { local $/; <$pipe> };
    ok(close $pipe, "$provider session resumes without its original config");
    is(JSON::PP->new->decode($resumed_output)->{status}, 'installed',
       'resuming preserves a successful installation');
}

done_testing();
