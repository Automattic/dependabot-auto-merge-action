<?php

declare(strict_types=1);

use Automattic\DependabotDirectories\Console\Version;
use KevinGH\Box\Compactor\Placeholder;

/*
 * The version a run reports. A source checkout reports `dev`; a PHAR reports
 * whatever Box stamped in at build time. The build case runs Version.php
 * through Box's own placeholder compactor, the step `box compile` applies to
 * every packaged file, and loads the result in a fresh PHP process.
 */

it('reports dev from a source checkout', function () {
    expect(Version::current())->toBe('dev');
});

it('maps an unstamped or empty placeholder to dev', function (string $stamped) {
    expect(Version::resolve($stamped))->toBe('dev');
})->with([
    'placeholder' => ['@tool_version@'],
    'empty' => [''],
]);

it('reports the stamp Box wrote', function (string $stamped) {
    expect(Version::resolve($stamped))->toBe($stamped);
})->with([
    'release tag' => ['v1.10.0'],
    'commit after a tag' => ['v1.9.1-4-gabc1234'],
    'short hash with no tag' => ['abc1234'],
]);

it('names the placeholder box.json.dist stamps', function () {
    $box = json_decode((string) file_get_contents(projectRoot().'/box.json.dist'), true, flags: \JSON_THROW_ON_ERROR);

    expect($box['git-version'] ?? null)->toBe(Version::PLACEHOLDER);
});

it('reports the tag from a build', function (string $tag) {
    $source = (string) file_get_contents(projectRoot().'/src/Console/Version.php');
    $stamped = (new Placeholder(['@'.Version::PLACEHOLDER.'@' => $tag]))->compact('Version.php', $source);

    $file = tempnam(sys_get_temp_dir(), 'version');
    file_put_contents($file, $stamped);

    try {
        $php = escapeshellarg(\PHP_BINARY);
        $script = escapeshellarg(sprintf(
            'require %s; echo Automattic\\DependabotDirectories\\Console\\Version::current();',
            var_export($file, true),
        ));
        $version = shell_exec("{$php} -r {$script}");
    } finally {
        unlink($file);
    }

    expect($version)->toBe($tag);
})->with(['v1.10.0', 'v1.9.1-4-gabc1234']);
