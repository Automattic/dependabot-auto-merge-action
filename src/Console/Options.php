<?php

declare(strict_types=1);

namespace Automattic\DependabotDirectories\Console;

/**
 * Every decision made on the command line.
 *
 * Gathered once, after parsing. Nothing downstream reads flags.
 */
final readonly class Options
{
    public const FORMAT_TEXT = 'text';
    public const FORMAT_JSON = 'json';

    /**
     * @param list<string> $include
     */
    public function __construct(
        public string $repository,
        public bool $dryRun = false,
        public bool $detectOnly = false,
        public bool $enableVersionUpdates = false,
        public bool $force = false,
        public bool $allowFullClone = false,
        public array $include = [],
        public ?string $pathsFromFile = null,
        public ?string $existingConfigFile = null,
        public string $format = self::FORMAT_TEXT,
    ) {
    }
}
