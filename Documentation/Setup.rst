Setup
=====

Dependencies are bash >= 3.2, git >= 2.33, `jq <https://jqlang.org/>`__
>= 1.6, curl, awk and coreutils, and Go >= 1.22 to build.

Install
-------

Download the `release tarball
<https://github.com/dilluti0n/sib/releases/latest>`__ or clone the
repository::

    git clone https://git.dilluti0n.com/sib.git

Global install::

    sudo make install

User install::

    make PREFIX="$HOME/.local" install

    # on macOS, add this line to .zshrc and rerun terminal
    export PATH="$HOME/.local/bin:$PATH"

Man pages are installed when built; run ``make doc`` first (needs
rst2man). The release tarball ships them prebuilt.

Init
----

Init the store::

    sib init

Check the defaults::

    $ sib status
    Sib:      /home/hskim/.sib
    Vendor:   openai
    Endpoint: https://api.openai.com/v1/responses
    Model:    gpt-6-luna
    API cmd:  sib plm openai
    Tools:    /usr/local/libexec/sib-core/tools

    HEAD: (unborn)

Vendors
-------

The defaults work out of the box for openai. To add a vendor and
switch to it::

    sib config edit # Inspect and edit the defaults
    sib config set vendor.cyberdyne.endpoint https://api.cyberdyne.com/v1/responses
    sib config set vendor.cyberdyne.model skynet-101-arnold
    sib config set vendor.cyberdyne.apiCmd 'sib plm openai'
    sib config set sib.vendor cyberdyne

API backend
-----------

``sib ask`` runs a shell command for each model response. Every vendor
needs one; ``sib plm openai`` speaks the OpenAI Responses API::

    sib config set vendor.openai.apiCmd 'sib plm openai'

``SIB_API_CMD`` overrides the selected vendor's command. The backend
reads the conversation as KeyFormat JSONL on stdin and writes only the
new traces as KeyFormat JSONL on stdout.  Use fd 3 for live display
and stderr for diagnostics. A nonzero exit status discards the
backend's output.

To invoke the OpenAI backend without running tools or moving HEAD::

    sib rev-jsonl HEAD | sib plm openai 3>/dev/tty

Anthropic Messages
------------------

Export ``ANTHROPIC_API_KEY`` and choose a model available to your account.
Keep authentication specific to the vendor when switching between APIs::

    sib config set vendor.anthropic.endpoint https://api.anthropic.com/v1/messages
    sib config set vendor.anthropic.model claude-sonnet-4-6
    sib config set vendor.anthropic.headerCmd \
        'printf "x-api-key: %s\n" "${ANTHROPIC_API_KEY:?}"'
    sib config set vendor.anthropic.apiCmd 'sib plm anthropic'
    SIB_VENDOR=anthropic sib status
    SIB_VENDOR=anthropic sib ask -nK

``SIB_VENDOR`` overrides ``sib.vendor`` for one command without changing
the saved configuration. To switch persistently, run
``sib config set sib.vendor anthropic``.

``PLM_MAX_TOKENS`` defaults to 4096. Set ``PLM_USE_STREAM=false``
for JSON instead of streaming, or ``PLM_THINKING='{"type":"adaptive"}'``
for models supporting adaptive thinking. Truncated responses fail rather
than running a partial tool call. Use ``sib config set sib.vendor openai``
to switch back.

Auth
----

Each vendor prints its auth headers with a ``headerCmd``, run on each
request::

    sib config set vendor.openai.headerCmd \
        'printf "Authorization: Bearer %s\n" "$OPENAI_API_KEY"'
    sib config set vendor.cyberdyne.headerCmd \
        'printf "Authorization: Bearer %s\n" "$(pass show cyberdyne)"'

Without one, no auth is sent. ``PLM_HEADER_CMD`` overrides the
selected vendor's command.

To sign in to Codex with ChatGPT, run ``sib oauth codex login``. Sib
tries to open your default browser. If it does not open, follow the
printed URL manually. Sib listens on the loopback interface
(port 1455) for the redirect. Return to the terminal to check that
sign-in succeeded. Then configure a model available to your account::

    sib config set vendor.codex.endpoint https://chatgpt.com/backend-api/codex/responses
    sib config set vendor.codex.model gpt-5.4
    sib config set vendor.codex.apiCmd 'sib plm openai'
    sib config set vendor.codex.headerCmd 'sib oauth codex'
    echo 'Hello' | SIB_VENDOR=codex sib ask

``sib oauth codex`` prints sensitive request headers, not login status.
It refreshes tokens in ``$SIB_DIR/auth/codex.json`` as needed. Keep
streaming enabled and use these headers only with the Codex endpoint.

``sib oauth claude login`` also accepts a browser redirect (port 53692
or a free port). See ``contrib/sib-claude`` for the backend and account
caveat.

If the browser runs on another machine, paste the entire localhost
redirect URL from its address bar into the waiting terminal, even if the
page fails to load. Keep this URL private. To skip both browser launch
and the listener,
use ``sib oauth codex login --headless`` (paste the redirect URL) or
``sib oauth claude login --headless`` (paste the displayed code).

Tools
-----

In a new store, ``sib init`` sets ``sib.tools`` to the installed tools
directory. To disable tools for the store::

    sib config unset sib.tools

Running ``sib init`` again leaves this setting alone.

``sib.tools`` names a directory. Sib reads ``tools.json`` there and runs
``<name>`` from the same directory without asking you first. If you used
to name the JSON file, set its directory instead::

    sib config set sib.tools '~/.sib/tools'

``PLM_TOOLS`` overrides the directory for one command. An empty value
disables tools::

    echo 'Summarize the conversation' | PLM_TOOLS= sib ask

Ask
---

::

    echo 'Why did Evangelion end like that?' | sib ask
    sib ask -rp HEAD~1 -m skynet-500   # Re-ask with other model

Now, enjoy! See the `tutorial <Tutorial.rst>`__ for what else it does.
