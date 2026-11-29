---
name: state-audit
description: Audit a codebase, directory, or module for implicit state machines that would drive concrete improvements if made explicit. Use on /build:state-audit.
args:
  - name: target
    description: The codebase, directory, or module to audit. Defaults to this codebase.
    required: false
---

Target: $ARGUMENTS (when empty, this codebase).

audit and find implicit state machines in the target that would drive concrete improvements if made explicit
