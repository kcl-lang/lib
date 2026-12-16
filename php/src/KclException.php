<?php

declare(strict_types=1);

namespace KclLib;

use RuntimeException;

/**
 * Every failure of the native dispatcher — an unknown RPC name, malformed
 * request bytes, or an error raised while executing the KCL program — is
 * reported in-band as a payload starting with the literal "ERROR:" prefix
 * (docs/abi.md §4). The service client strips the prefix and raises this
 * exception with the remainder as the message.
 *
 * The high-level API ({@see Kcl}) raises it as well: for the `err_message` of
 * a run or validation, and when a result is not what the caller asked for.
 */
final class KclException extends RuntimeException
{
}
