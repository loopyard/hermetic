Logger.configure(level: String.to_atom(System.get_env("LOG", "info")))
# The soak (test/soak_test.exs) and the long simulation (test/simulation_test.exs)
# run only when asked: mix test --only soak, mix test --only simulation
ExUnit.start(exclude: [:soak, :simulation])
