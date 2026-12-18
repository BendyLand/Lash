# Lash (Labeled Shell)

Lash is a lightweight, dependency-free alternative to tools like make or just. Written in Zig, it offers a small binary and a simple workflow for running named shell command blocks defined in a `lashfile`.

## Overview

Lash reads a file named `lashfile`, parses labeled sections (similar to Makefile targets or Justfile recipes) and global variables, and executes the shell commands associated with the requested label. It defaults to `bash`, while supporting other shells such as `zsh`, `ksh`, `dash`, `sh`, `fish`, `nu` (Nushell), and more.

## Why Lash?

 - Small binary: implemented in Zig for minimal footprint
 - Simple syntax: just write shell commands under a label
 - Flexible shell support: defaults to `bash`, configurable per-invocation, per-`lashfile`, or via environment variable

## Example

Your `lashfile` might look like this:

```just
build:
    echo "Compiling..."
    zig build

clean:
    rm -rf zig-cache
    echo "Cleaned."
```

Then run:

```bash
lash build
```

This executes the `build` section in a temporary shell script.

## Selecting a Shell

Lash resolves which shell to use in the following order of precedence:

1. **CLI flag**: `lash -s <shell> <target>` or `lash --shell <shell> <target>` (also `--shell=<shell>`)
2. **`lashfile` setting**: `LASH_SHELL="<shell>"` at the top of your `lashfile`
3. **Environment variable**: `LASH_SHELL=<shell>`
4. **Default**: `bash`

For example, using `fish` in a `lashfile`:

```fish
LASH_SHELL="fish"

set GREETING "Hello from fish"

greet:
    echo $GREETING
```

Or using Nushell (`nu`):

```nu
LASH_SHELL="nu"

let GREETING = "Hello from Nushell"

greet:
    print $GREETING
```

## Usage

```bash
lash [-s|--shell <shell>] <section>|<global>|<command>
```
 - `section` is the label of the command block you want to run.
 - `global` evaluates and prints the value of a top-level global variable.
 - `commands`: `sections`, `globals`, `print <name>`, `completions`, `help`.
 - `lashfile` must be present in the current working directory when running sections or inspecting a file.
 - Commands must be indented (with spaces or tabs) beneath a label ending in `:`.

## Notes

 - The contents of each section (with any top-level global variables prepended) are wrapped in a temporary script with the appropriate shebang and executed by the selected shell.
 - Errors during command execution are printed to stderr.
 - Temporary script cleanup is handled automatically, including on terminating signals.
 - Output is streamed directly to stdout/stderr.

## Building

To build Lash from source (requires Zig):

```bash
zig build --release=small # for the main benefit over just
```

## License

This project is licensed under the [MIT License](./LICENSE).

