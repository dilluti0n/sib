Reserved keys
=============

A trace is a set of string keys and string values. In JSONL, each line
is one trace. A chain is a sequence of traces, not necessarily one trace
per turn: a single reply can contain reasoning, text and several calls.

Keys without a colon carry the conversation data needed by model APIs.
These keys are inspired by the item fields in `Open Responses
<https://www.openresponses.org/specification>`__. A backend maps them
to its own API, not necessarily under the same names.

+-----------------------+----------------------------------------------+
| key                   | meaning                                      |
+=======================+==============================================+
| ``type``              | ``message`` (default), ``function_call``,    |
|                       | ``function_call_output``, ``reasoning``      |
+-----------------------+----------------------------------------------+
| ``content``           | Payload: message text, call arguments, call  |
|                       | output, raw reasoning text                   |
+-----------------------+----------------------------------------------+
| ``summary``           | ``reasoning``. Visible thinking text or      |
|                       | summaries joined by blank lines              |
+-----------------------+----------------------------------------------+
| ``role``              | ``message`` only. ``user``, ``assistant``,   |
|                       | ``system``, ``developer``                    |
+-----------------------+----------------------------------------------+
| ``call_id``           | ``function_call``, ``function_call_output``. |
|                       | Pairs a call with its output                 |
+-----------------------+----------------------------------------------+
| ``name``              | ``function_call``. Function name             |
+-----------------------+----------------------------------------------+
| ``encrypted_content`` | ``reasoning``. Opaque encrypted reasoning,   |
|                       | preserved verbatim                           |
+-----------------------+----------------------------------------------+
| ``status``            | Present only when not ``completed``          |
+-----------------------+----------------------------------------------+

Function arguments are JSON serialized as a string in ``content``.
Only replay opaque data to a compatible API.

Namespaced keys
---------------

A colon separates a namespace from a key. Harnesses and backends may
ignore namespaces they do not recognize. Do not forward these keys as
literal API fields.

The ``anthropic:`` namespace holds API-specific replay data on
``reasoning`` traces. For a signed thinking block, store the exact text
in ``summary`` and the signature in ``anthropic:signature``. For a
redacted thinking block, store the opaque payload in ``anthropic:data``
without a summary. Neither block uses ``encrypted_content``.

Others like ``sib:`` namespace holds metadata used by each front-end
tool, not the API

For example, sib uses ``sib:model`` to recod the model information.

Rules for compatibility
-----------------------

- Keys must match ``[A-Za-z_][A-Za-z0-9._:-]*``.
- ``type`` defaults to ``message``; the other reserved keys depend on it.
- The commit date is fixed at ``999999999 +0000``, with author and
  committer ``Sibyl <sib@local>``. Through this, we can obtain the same
  hash for the same conversation chain.
