<?php

declare(strict_types=1);

namespace Automattic\DependabotDirectories\Exception;

/**
 * `--paths-from-file` lists a file the detector reads, but the blobs
 * directory has no copy of it.
 *
 * The path list says the file exists, so this is a gap in the input, not an
 * absent file. Reading it as absent would treat a workspace as undeclared and
 * change the mappings without a word (QAO-942).
 */
final class MissingBlobException extends \RuntimeException
{
    public function __construct(string $path, string $pathsFile, string $blobFile)
    {
        parent::__construct(sprintf('%s is in %s, but %s does not exist', $path, $pathsFile, $blobFile));
    }
}
