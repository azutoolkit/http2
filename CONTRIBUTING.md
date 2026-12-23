# Contributing

Bug reports and pull requests are welcome. For anything larger than a fix, open an issue first, so that we agree on the
approach before you spend time on it. Report vulnerabilities privately, as [SECURITY.md](SECURITY.md) describes.

## Set up

Crystal 1.22.1 or newer. There is nothing else to install: the shard has no dependencies.

```bash
crystal spec                               # everything, with a 2 second fuzz run
FUZZ_SECONDS=60 crystal spec spec/http2/fuzz_spec.cr   # a longer fuzz run; FUZZ_SEED repeats one
crystal tool format --check src spec samples benchmark
script/h2spec                              # h2spec, strict; H2SPEC names its binary
crystal run --release spec/support/soak.cr -- 60       # a server under abuse, for a minute
benchmark/run origin/master                # what a change costs or saves; needs h2load and valgrind
```

## What a change needs

- **A spec that fails without it.** For a rule of the protocol, name the RFC section. For a limit or a defence, the spec
  must fail when the check is removed.
- **The conformance suite stays green:** [h2spec](https://github.com/summerwind/h2spec).
- **Formatted code**, and documentation in `README.md` when behaviour or an option changes.
- One subject per pull request, with a message that says why.

## Where code may come from

This is an independent implementation. Write from the specifications: RFC 9113 (HTTP/2), RFC 7541 (HPACK) and RFC 9110 (HTTP semantics).
Do not copy or translate code or tests from other implementations, whatever their license. By contributing you state that the
work is yours to give and agree to license it under the [MIT license](LICENSE).

## Review

`master` is protected: changes arrive by pull request, with one approval and green CI. A first-time contributor's CI run may
wait until a maintainer starts it.

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
