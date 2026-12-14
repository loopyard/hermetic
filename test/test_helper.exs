Logger.configure(level: String.to_atom(System.get_env("LOG", "info")))
ExUnit.start()
