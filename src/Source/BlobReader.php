<?php

declare(strict_types=1);

namespace Automattic\DependabotDirectories\Source;

use Automattic\DependabotDirectories\Exception\MissingBlobException;

/**
 * The one slice of the repository detection reads beyond the path list:
 * individual files, for workspace declarations.
 */
interface BlobReader
{
    /**
     * One file's contents by repo-relative path.
     *
     * Null means "treat the file as absent". Every failure mode collapses to
     * that, exactly as the silenced original call did, except that the
     * offline reader throws when its own path list names the file.
     *
     * @throws MissingBlobException
     */
    public function readBlob(string $path): ?string;
}
