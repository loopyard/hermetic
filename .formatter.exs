# Used by "mix format"
dsl = [call: 2, call: 3, call: 4, cast: 2, cast: 3, cast: 4, hello: 2]

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test,laws}/**/*.{ex,exs}"],
  # The project writes them the way its users do.
  locals_without_parens: dsl,
  # Apps with `import_deps: [:hermetic]` write contracts and routers
  # without parentheses, as the docs do.
  export: [locals_without_parens: dsl]
]
