Logger.configure(level: String.to_atom(System.get_env("LOG", "info")))
# The laws (test/laws) are checked by Lean, through Lynx; without Lean
# installed (`lake` on the path) they are left out, and CI runs them.
ExUnit.start(exclude: if(System.find_executable("lake"), do: [], else: [:laws]))
