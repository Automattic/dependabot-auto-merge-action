<?php

declare(strict_types=1);

use Automattic\DependabotDirectories\Console\Application;

/*
 * --format=json: one JSON document on stdout for a machine reader (the
 * platform-workflows audit), in place of the text report. The text report's
 * bytes are pinned by GoldenTest; these pin the JSON shape.
 */

/**
 * Run the tool with stdout and stderr kept apart, since the JSON contract is
 * "stdout parses", which a merged stream cannot show.
 *
 * @param list<string> $args
 *
 * @return array{int, string, string} the exit code, stdout and stderr
 */
function runSplit(array $args): array
{
    $out = fopen('php://memory', 'r+b');
    $err = fopen('php://memory', 'r+b');
    if (false === $out || false === $err) {
        throw new RuntimeException('cannot open an in-memory stream');
    }

    $code = Application::execute($args, $out, $err);

    rewind($out);
    rewind($err);
    $result = [$code, (string) stream_get_contents($out), (string) stream_get_contents($err)];
    fclose($out);
    fclose($err);

    return $result;
}

/**
 * @param list<string> $extra
 *
 * @return array{int, array<string, mixed>, string} the exit code, the decoded report and stderr
 */
function jsonRun(string $tree, ?string $config, array $extra): array
{
    $args = ['acme/widgets', '--format=json', '--paths-from-file', fixturePath('trees', $tree.'.paths')];
    if (null !== $config) {
        $args[] = '--existing-config';
        $args[] = fixturePath('dependabot', $config);
    }

    [$code, $out, $err] = runSplit(array_merge($args, $extra));

    $report = json_decode($out, true, flags: \JSON_THROW_ON_ERROR);
    expect($report)->toBeArray();

    /** @var array<string, mixed> $report */
    return [$code, $report, $err];
}

// --- shape ------------------------------------------------------------------

it('prints only the detected mappings in detect-only mode', function () {
    [$code, $report] = jsonRun('root-npm', null, ['--detect-only']);

    expect($code)->toBe(0);
    expect($report['schema_version'])->toBe(1);
    // A source checkout is never stamped. A release PHAR carries its tag,
    // checked against the tag in release.yml.
    expect($report['tool_version'])->toBe('dev');
    expect($report['repository'])->toBe('acme/widgets');
    expect($report['mode'])->toBe('detect-only');
    expect($report['exit_code'])->toBe(0);
    expect($report['detected'])->toBe([
        ['ecosystem' => 'github-actions', 'directory' => '/', 'glob' => false, 'members' => []],
        ['ecosystem' => 'npm', 'directory' => '/', 'glob' => false, 'members' => []],
    ]);
    // Detect-only stops before the config is read, so nothing was planned.
    expect($report['missing'])->toBeNull();
    expect($report['config'])->toBeNull();
});

it('reports a glob with the directories it stands for', function () {
    [, $report] = jsonRun('composer-siblings', null, ['--detect-only']);

    $globs = array_values(array_filter($report['detected'], static fn (array $b): bool => $b['glob']));
    expect($globs)->toHaveCount(1);
    expect($globs[0]['ecosystem'])->toBe('composer');
    expect($globs[0]['directory'])->toBe('/projects/plugins/*');
    expect($globs[0]['members'])->toContain('/projects/plugins/a');
});

it('lists only the gap in dry-run mode, with the proposed file and its diff', function () {
    [$code, $report] = jsonRun('composer-siblings', 'partial-commented.yml', ['--dry-run']);

    expect($code)->toBe(0);
    expect($report['mode'])->toBe('dry-run');
    // The glob is degraded to singular entries, as in the text report.
    expect($report['missing'])->toBe([
        ['ecosystem' => 'composer', 'directory' => '/projects/plugins/b', 'glob' => false, 'members' => []],
        ['ecosystem' => 'composer', 'directory' => '/projects/plugins/c', 'glob' => false, 'members' => []],
    ]);
    expect($report['config']['path'])->toBe('.github/dependabot.yml');
    expect($report['config']['present'])->toBeTrue();
    expect($report['config']['proposed'])->toContain('directory: "/projects/plugins/b"');
    expect($report['config']['diff'])->toStartWith('--- a/.github/dependabot.yml')
        ->toContain('+    directory: "/projects/plugins/c"');
});

it('reports an empty gap and no proposal when the config already covers everything', function () {
    [$code, $report] = jsonRun('composer-single', 'covered-singular.yml', ['--dry-run']);

    expect($code)->toBe(0);
    expect($report['missing'])->toBe([]);
    expect($report['config']['present'])->toBeTrue();
    expect($report['config']['proposed'])->toBeNull();
    expect($report['config']['diff'])->toBeNull();
});

it('reports an empty gap when nothing is detected', function () {
    [$code, $report] = jsonRun('no-manifests', null, ['--dry-run']);

    expect($code)->toBe(0);
    expect($report['detected'])->toBe([]);
    expect($report['missing'])->toBe([]);
});

it('marks a config that does not exist yet as absent', function () {
    [, $report] = jsonRun('composer-single', null, ['--dry-run']);

    expect($report['config']['present'])->toBeFalse();
    expect($report['config']['diff'])->toStartWith('--- a/.github/dependabot.yml');
});

it('carries every directory behind a grouped note, not the printed sample', function () {
    [, $report] = jsonRun('yarn-workspaces', null, ['--detect-only']);

    $shadowed = array_values(array_filter(
        $report['notes'],
        static fn (array $n): bool => str_contains($n['message'], 'shadowed by the workspace'),
    ));
    expect($shadowed)->toHaveCount(1);
    expect($shadowed[0]['directories'])->toContain('/packages/b');

    $summary = $report['summary'];
    expect($summary['notes'])->toBe(count($report['notes']));
});

it('still prints a report on a refusal, with the failure and exit code 1', function () {
    [$code, $report, $err] = jsonRun('composer-single', 'anchors.yml', ['--dry-run']);

    expect($code)->toBe(1);
    expect($report['exit_code'])->toBe(1);
    expect($report['failures'])->toHaveCount(1);
    expect($report['failures'][0])->toContain('anchors');
    expect($report['summary']['failed'])->toBe(1);
    // The run stopped before planning.
    expect($report['missing'])->toBeNull();
    // Failures still reach stderr for a human reading the CI log.
    expect($err)->toContain('✗  ');
});

it('reports a missing workspace blob as a failure', function () {
    $pathsFile = sys_get_temp_dir().'/missing-blob-'.bin2hex(random_bytes(6)).'.paths';
    file_put_contents($pathsFile, "package.json\npackage-lock.json\n");

    [$code, $out] = runSplit(['acme/widgets', '--format=json', '--dry-run', '--paths-from-file', $pathsFile]);
    unlink($pathsFile);

    $report = json_decode($out, true, flags: \JSON_THROW_ON_ERROR);
    expect($code)->toBe(1);
    expect($report['exit_code'])->toBe(1);
    expect($report['failures'])->toHaveCount(1);
    expect($report['failures'][0])->toStartWith('package.json is in ');
    // Detection stopped, so nothing was decided.
    expect($report['detected'])->toBe([]);
    expect($report['missing'])->toBeNull();
});

it('writes nothing but the JSON document to stdout', function () {
    [, $out] = runSplit([
        'acme/widgets', '--format=json', '--dry-run',
        '--paths-from-file', fixturePath('trees', 'mixed-monorepo.paths'),
    ]);

    expect(json_decode($out, true))->toBeArray();
    expect($out)->not->toContain('Scanning ')->not->toContain('Summary: ');
});

// --- the default and the command line ----------------------------------------

it('keeps the text report by default and for --format=text', function () {
    [, $default] = detectFixture('root-npm');
    [, $text] = detectFixture('root-npm', ['--format=text']);

    expect($default)->toStartWith('Scanning acme/widgets');
    expect($text)->toBe($default);
});

it('rejects an unknown format', function () {
    [$code, $out] = runTool(['acme/widgets', '--format=yaml', '--detect-only']);

    expect($code)->toBe(2);
    expect($out)->toContain("invalid format 'yaml'");
});

it('refuses --format=json on a run that writes', function () {
    // A write run's report is the pull request; the JSON report describes a
    // decision, and only the read-only modes stop at one.
    [$code, $out] = runTool(['acme/widgets', '--format=json']);

    expect($code)->toBe(2);
    expect($out)->toContain('--format=json needs --dry-run or --detect-only');
});

it('emits exactly the top-level fields the README documents', function () {
    // The README's --format=json list is the contract a reader codes
    // against. A field added here without the README, or the reverse, fails.
    $readme = (string) file_get_contents(projectRoot().'/README.md');
    $section = substr($readme, (int) strpos($readme, '`--format=json` is for scripts'));
    $section = substr($section, 0, (int) strpos($section, 'Failures still go to stderr'));
    preg_match_all('/^- `([a-z_]+)`(?:,? and `([a-z_]+)`)?/m', $section, $m);
    // A bullet may name a second field after its first sentence.
    preg_match_all('/^- `[a-z_]+`.*?, and `([a-z_]+)`/m', $section, $second);
    $documented = array_values(array_unique(array_filter(array_merge($m[1], $m[2], $second[1]))));
    sort($documented);

    [, $report] = jsonRun('root-npm', null, ['--dry-run']);
    $emitted = array_keys($report);
    sort($emitted);

    expect($documented)->toBe($emitted);
});
