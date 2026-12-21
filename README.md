# Gandalf

Emacs client written for reviewing PRs on GitHub. It uses the `gh`
command in the background. Uses non blocking IO.

Gives one buffer per PR you review. The buffer renders everything
about the PR, description, reviewers, comments, suggestions and so
on. Each block and file can be collapsed and expandeded by hiting the
`<tab>` key.

Comments can be written at any block where you would in the web
interface. This pops open a new buffer where the user can enter the
comment, and is applied with `C-c C-c` and cancelled with `C-c C-k`.

For comment threads, you can click the `[Reply]` link to write a
comment and on code diff lines, you can comment on that specific line
by running `M-x gandalf-comment`.

Each reviewer comment, there is a link to resolve that comment
(thread).

The code diffs are rendered using standard Emacs syntax highligting.

# Logging

All output from `gandalf` is written two a buffer `*gandalf*`, for
instance, all `gh` commands that it executes are printed here. These
can be copied and pasted into your shell if you want to run thees
manually.

# Gandalf commands

## gandalf-list-prs

<img
  src="doc/gandalf-list-prs.png"
  alt="list PRs"
/>

Lists all PRs that the user has created, been assigned, been asked to
review, or has reviewed (see `gandalf-list-queries`). Hitting
`RET` on any of these opens the PR in a dedicated buffer using
`gandalf-view-pr`. Hitting `g` updates the list.

Hitting `l` toggles the long list, which also includes merged and
closed PRs, marked `[merged]` and `[closed]`. Use `f` to pick a single
state (open, closed, merged or all).

## gandalf-view-pr

<img
  src="doc/gandalf-view-pr-desc-and-checks.png"
  alt="view PR desc and checks"
/>

When invoked manually, prompts for a URI to a PR. Gandalf uses `gh` to
get the actual data and renders these in a dedicated Emacs
buffer. Hitting `g` updates the PR buffer.

By default, all resolved threads are collapsed. All unresolved threads
are fully expanded.

You can jump between the different sections and code hunks using `n` and `p`:

<img
  src="doc/gandalf-view-pr-diff.png"
  alt="view PR diff"
/>

You can add a comment just about anywhere by hitting `c`:

<img
  src="doc/gandalf-view-pr-add-comment.png"
  alt="view PR add comment"
/>

## gandalf-copy-uri

Will copy the URI to the thing at point. E.g. if invoked when point is
on a comment, it will copy the public URI to the web interface where
one can browse that comment. Same for code diffs, where
`gandalf-copy-uri` would copy the link to that line of code for the
correct branch.

# Installation

Load `gandalf.el` and be sure [gh](https://cli.github.com/) is set up
correctly.

# Tests

Unit tests for `gandalf.el` lives in `gandalf_test.el` and are run with:

```text
$ make test
```

# Fast navigation

Blistering fast navigation: hit `n` and `p` to jump to the next and
previous section. If you're inside code diff, the shortcuts take you
to the next and previous hunk.

# Local checkouts

Hitting `RET` on a diff line takes you to that line in your local
checkout of the repository. Unless you opened the PR from inside a
checkout, Gandalf looks for it in `~/src/<host>/<org>/<repo>`, where
`<host>` is the first part of the GitHub domain and `<org>` is the
organization in lower case. So `skybert.ghe.com:Rivendell/ifga-api` is
looked for in `~/src/skybert/rivendell/ifga-api`.

If you keep all your checkouts in one directory, set:

```lisp
(setq gandalf-src-base-dir "~/src")
```

and `skybert.ghe.com:Rivendell/ifga-api` is looked for in `~/src/ifga-api`.

# Debugging Gandalf

Gandalf will produce more verbose logs, helping you debugging
connectivity issues if you enable this:

```lisp
(setq gandalf-debug t)
```

# Author

This code is purely vibe coded using Claude. I've only written the
README.

I 100% respect if you don't want to use it because it's vibed, I only
put this out there because it solved the need I had in a much better
way than the other approaches I tried in Emacs and I thought others
might find it useful as well.

# LICENSE

Released under GPLv3.
