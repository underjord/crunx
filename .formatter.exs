# Used by "mix format"
[
  inputs: [
    "{mix,.formatter}.exs",
    "{config,lib}/**/*.{ex,exs}",
    "test/*.exs",
    "test/{crunx,integration,support}/**/*.{ex,exs}",
    # The firmware project for the qemu tests, but not its deps and _build
    "test/qemu/mix.exs",
    "test/qemu/{config,lib}/**/*.{ex,exs}"
  ]
]
