<?php

declare(strict_types=1);

namespace Automattic\DependabotDirectories\Console;

/**
 * The release the tool was built from.
 *
 * Box stamps it into the PHAR at build time: `box.json.dist` maps its
 * `git-version` placeholder to {@see self::PLACEHOLDER}, and Box replaces every
 * `@tool_version@` in the packaged source with `git describe --tags HEAD`. A
 * PHAR built from a tag reports that tag, one built from a later commit
 * reports something like `v1.9.1-4-gabc1234`.
 *
 * A source checkout is never stamped, so the literal survives and the tool
 * reports `dev`.
 */
final class Version
{
    /** The key `box.json.dist` maps `git-version` to. */
    public const PLACEHOLDER = 'tool_version';

    public const DEV = 'dev';

    /**
     * Box rewrites this literal in the PHAR. Nothing else in this file may
     * spell the placeholder out in full, or Box would rewrite that too.
     */
    private const STAMPED = '@tool_version@';

    public static function current(): string
    {
        return self::resolve(self::STAMPED);
    }

    /**
     * Map a stamp to the version to report: the stamp itself when Box
     * replaced it, `dev` when the placeholder is still there.
     */
    public static function resolve(string $stamped): string
    {
        if ('' === $stamped || $stamped === '@'.self::PLACEHOLDER.'@') {
            return self::DEV;
        }

        return $stamped;
    }
}
