<?php

declare(strict_types=1);

namespace Automattic\DependabotDirectories\Report;

use Automattic\DependabotDirectories\Config\ConfigFile;
use Automattic\DependabotDirectories\Console\Version;
use Automattic\DependabotDirectories\Detection\Block;

/**
 * What a read-only run decided, gathered as it goes and rendered as one JSON
 * document for `--format=json`.
 *
 * The pipeline fills the fields it reaches. A field the run stopped before is
 * left null, so a reader can tell "nothing missing" (an empty list) from "never
 * planned" (null).
 *
 * The shape is a contract with the platform-workflows audit, versioned by
 * SCHEMA_VERSION. Add fields freely; renaming or removing one bumps it.
 */
final class JsonReport
{
    public const SCHEMA_VERSION = 1;

    /** @var list<Block> */
    public array $detected = [];

    /** @var list<Block>|null */
    public ?array $missing = null;

    /** Whether the run reached the config stage at all. */
    public bool $configRead = false;

    public bool $configPresent = false;

    public ?string $proposed = null;

    public ?string $diff = null;

    public function __construct(
        public readonly string $repository,
        public readonly string $mode,
    ) {
    }

    public function render(Reporter $reporter, int $exitCode): string
    {
        $config = null;
        if ($this->configRead) {
            $config = [
                'path' => ConfigFile::PATH,
                'present' => $this->configPresent,
                'proposed' => $this->proposed,
                'diff' => $this->diff,
            ];
        }

        $report = [
            'schema_version' => self::SCHEMA_VERSION,
            'tool_version' => Version::current(),
            'repository' => $this->repository,
            'mode' => $this->mode,
            'exit_code' => $exitCode,
            'detected' => self::blocks($this->detected),
            'missing' => null === $this->missing ? null : self::blocks($this->missing),
            'config' => $config,
            'notes' => $reporter->notes,
            'failures' => $reporter->failures,
            'summary' => [
                'ok' => $reporter->okCount,
                'changed' => $reporter->changedCount,
                'notes' => $reporter->noteCount,
                'failed' => $reporter->failCount,
            ],
        ];

        return json_encode(
            $report,
            \JSON_PRETTY_PRINT | \JSON_UNESCAPED_SLASHES | \JSON_UNESCAPED_UNICODE | \JSON_THROW_ON_ERROR,
        )."\n";
    }

    /**
     * @param list<Block> $blocks
     *
     * @return list<array{ecosystem: string, directory: string, glob: bool, members: list<string>}>
     */
    private static function blocks(array $blocks): array
    {
        return array_map(static fn (Block $block): array => [
            'ecosystem' => $block->ecosystem->value,
            'directory' => $block->directory,
            'glob' => $block->isGlob,
            'members' => $block->isGlob ? $block->members : [],
        ], $blocks);
    }
}
