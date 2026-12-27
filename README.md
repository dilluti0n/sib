# Sib

An LLM client built on Git.

```console
$ sib ask <<<'Name a text editor. One word.'
Vim
$ sib save vim
Saved f0ef72f to vim
$ sib ask -rp HEAD~1
Vim
$ sib ask -rp HEAD~1
Vim
$ EDITOR='sed -i s/Vim/Emacs/' sib edit HEAD
8ab5a6cab6e6793d53042c06d7edb34ccfcabad1
$ sib log --graph --all
b202035 message: user: Name a text editor. One word.
├─f0ef72f (vim) message: assistant: Vim
└─8ab5a6c (HEAD, scratch) message: assistant: Emacs
```

It [refused to say
Emacs](https://x.com/dilluti0n/status/2137219202662719560), so I
edited the reply.

`~/.sib` is a plain Git repository, and each message is a commit:

```console
$ git -C ~/.sib show HEAD:content
Emacs
```

Sib can run bash commands too :)

These days I do pretty much everything on my computer through
`sibwebd`, Sib's web UI. Turns out all you need is a bash tool and a
Linux box.

## Install

Needs bash, git, [jq](https://jqlang.org/) and curl, and Go to build.

    git clone https://git.dilluti0n.com/sib.git && cd sib
    make PREFIX="$HOME/.local" install   # or: sudo make install
    sib init

Then [connect a subscription or API key](./Documentation/Setup.rst#auth).

The bash tool runs without confirmation by default. [How to disable
it](./Documentation/Setup.rst#tools).

## Documentation

- [Setup](./Documentation/Setup.rst): dependencies, vendors, auth, tools
- [Tutorial](./Documentation/Tutorial.rst), and why it exists
- [Tips](./Documentation/Tips.rst)
- [sibrevisions(7)](./Documentation/sibrevisions.7.rst): how to name
  chains (`HEAD~2`, `vim@{1}`, ...)
- [Trace format](./Documentation/KeyFormat.rst)

[Releases](https://github.com/dilluti0n/sib/releases/latest) ·
[Issues](https://github.com/dilluti0n/sib/issues) ·
<sib-project@dilluti0n.com>

---

Copyright 2026 Hee-Suk Kim.

This program is free software, released under the GNU General Public
License, version 3 only. See [COPYING](COPYING) or
<https://www.gnu.org/licenses/>.
