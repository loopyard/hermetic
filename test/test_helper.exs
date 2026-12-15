Logger.configure(level: String.to_atom(System.get_env("LOG", "info")))
# The soak (test/soak_test.exs) runs only when asked: mix test --only soak
ExUnit.start(exclude: [:soak])
