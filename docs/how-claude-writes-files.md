# How Claude was writing files to your local file system in this session

You asked exactly how the file writes to this project happened. Here's the
real mechanism, not a simplified version.

## 1. You connected a folder, which is what made direct writes possible

At the start of this session you selected/connected the
`Pluto_NOAA_Radio` folder on your computer. That connection is what gave
Claude direct read/write access to the real files in that folder -
`web/app.js`, `web/index.html`, `web/app.css`, everything under `deploy/`
and `docs/`, etc. Without a connected folder, Claude only has a temporary
scratchpad that isn't visible to you at all; every file edit in this
session went straight to your actual project folder because it was
connected.

## 2. Two different tools were used, for two different kinds of change

**`Edit`** - targeted find-and-replace. Given an exact block of existing
text and a replacement, it changes only that block, leaving the rest of
the file untouched. This is what was used for almost every change in this
session: adding the `continuous=true` param back, reworking
`tuneAndPlay()`'s retune logic, adding the prebuffer, restructuring
`index.html`'s dashboard section, etc. `Edit` refuses to run against a file
Claude hasn't read yet in the same session - that's a safeguard against
editing blind, based on stale assumptions about what the file currently
contains.

**`Write`** - full file creation or full overwrite. Used for brand-new
files (`deploy/setup-pluto-auth.sh`, `docs/firmware-bug-report-*.md`,
`docs/deploy-script-howto.md`, this file) and for the one full rewrite of
`app.css` where enough of the file was changing at once that a targeted
edit would have been less clear than just writing the new version outright.
Like `Edit`, `Write` requires having read the file first if it already
exists, for the same reason.

Both tools operate on the real path on your machine - there is no
intermediate "temp copy" for a connected folder. When a change is
reported as made, it has already landed on disk in your project folder,
the same as if you'd typed it into an editor yourself. Nothing needed to
be manually "saved" or "synced" afterward.

## 3. A separate sandboxed shell was used for running commands, not for editing project files

Alongside the file tools, Claude has access to an isolated Linux shell
(used in this session for things like checking `git status`, `chmod +x`
on the new setup script, and inspecting uploaded firmware contract files).
That shell has the same connected folder available to it, but mounted at
a different, session-specific internal path - not the Windows path you'd
recognize. In this session, that shell was used only for read-only
inspection and small filesystem operations like setting the executable
bit on `deploy/setup-pluto-auth.sh` - the actual content of every project
file was written through `Edit`/`Write` against the real path, not
piped through the shell.

## 4. What was deliberately never done

- Files were never deleted or renamed in your connected folder without
  asking first.
- Nothing was written outside the connected folder except this session's
  own temporary scratchpad (used for drafting/large intermediate work, not
  for anything you were shown as a finished file).
- Credentials (the SCP/SSH password setup) were deliberately written
  *outside* this project folder entirely - to your home directory,
  permission-locked - specifically so a secret could never end up sitting
  inside a folder that might later be put under version control.

## Summary

Every file change you saw in this session was a direct `Edit` (targeted
replace) or `Write` (full create/overwrite) against the real file at its
real path inside the `Pluto_NOAA_Radio` folder you connected - no staging
area, no manual sync step, no shell scripting standing in between for the
actual content changes.
