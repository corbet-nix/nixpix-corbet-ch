Checks are selected through `.ci/ccid.toml` and run by the pinned shared ccid runner on a trusted worker.

The default selection is `native,list,all-systems`: the six flake checks (`package`, `eval-tests`, `scripts`, `keeper-app`, `image`, `cli`) on x86_64-linux, which is the only declared system. Native Linux success does not certify a foreign architecture, a separately selected image or hardware gate, or publication. Use `list` to inspect available native Nix checks, and select existing results or affected checks before scheduling more work.

There are no VM tests: the modules are evaluated on both planes, and the generated scripts and the real programs are run in the build sandbox.
