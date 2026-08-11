# Point the tool registry at a throwaway dir so tests don't pollute tools/,
# then restart the app so the registry picks it up.
tmp = Path.join(System.tmp_dir!(), "malleable_test_tools_#{System.os_time(:millisecond)}")
File.mkdir_p!(tmp)
System.put_env("MALLEABLE_TOOLS_DIR", tmp)

Application.stop(:malleable)
{:ok, _} = Application.ensure_all_started(:malleable)

ExUnit.start()
