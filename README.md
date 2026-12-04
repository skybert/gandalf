# Gandalf

Emacs client written for reviewing PRs on GitHub. It uses the `gh`
command in the background. Uses non blocking IO.

Gives one buffer per PR you review. The buffer renders everything
about the PR, description, reviewers, comments, suggestions and so
on. Each block and file can be collapsed and expandeded by hiting the
`<tab>` key.

Comments can be written at any block where you would in the web
interface. Render a link to make a reply. This pops open a new buffer
where the user can enter the comment, and is applied with `C-c C-c`
and cancelled with `C-c C-k`.

Each reviewer comment, there is a link to resolve that comment
(thread).

The code diffs are rendered using standard Emacs syntax highligting.

# Logging
All output from `gandalf` is written two a buffer `*gandalf*`, for
instance, all `gh` commands that it executes are printed here.

# Gandalf commands

## gandalf-list-prs

Lists all PRs that the user has been assigned, or has created. Hitting
`RET` on any of these opens the PR in a dedicated buffer using
`gandalf-view-pr`. Hitting `g` updates the list.
  
## gandalf-view-pr

When invoked manually, prompts for a URI to a PR. Gandalf uses `gh` to
get the actual data and renders these in a dedicated Emacs
buffer. Hitting `g` updates the PR buffer.

By default, all resolved threads are collapsed. All unresolved threads
are fully expanded.

# Installation

Load `gandalf.el` and be sure [gh]() is set up correctly, see its upstream doc.

# Tests

Unit tests for `gandalf.el` lives in `gandalf_test.el` and are run with:

```text
$ make test
```

# LICENSE

Released under GPLv3.
