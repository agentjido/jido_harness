defmodule Jido.Harness.PortProcessDriverTest do
  # The driver Windows uses, through the process manager. It runs on every
  # system, so the child here is the system's own command interpreter, given
  # the few commands both of them understand.
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.{ProcessDriver, Signal, SignalFactory}
  alias Jido.Harness.ProcessDriver.Port, as: PortDriver
  alias Jido.Harness.ProcessSpec

  setup do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-port-test-#{System.unique_integer([:positive])}")
    manager = Application.get_env(:jido_harness, :process_manager)
    driver = Application.get_env(:jido_harness, :process_driver)
    Application.put_env(:jido_harness, :process_manager, %{journal_dir: journal_dir})
    Application.put_env(:jido_harness, :process_driver, PortDriver)

    on_exit(fn ->
      cleanup_processes()
      restore(:process_manager, manager)
      restore(:process_driver, driver)
      File.rm_rf!(journal_dir)
    end)

    :ok
  end

  test "Windows gets this driver and every other system erlexec" do
    assert ProcessDriver.default({:win32, :nt}) == PortDriver
    assert ProcessDriver.default({:unix, :linux}) == ProcessDriver.Erlexec
    assert ProcessDriver.default({:unix, :darwin}) == ProcessDriver.Erlexec
  end

  test "the driver hands the owner the output and ends with the exit code" do
    argv = if windows?(), do: ["/d", "/c", "echo", "direct"], else: ["-c", "echo direct"]
    {:ok, spec} = ProcessSpec.new(%{executable: interpreter(), argv: argv})
    Process.flag(:trap_exit, true)

    assert {:ok, pid, os_pid} = PortDriver.start(spec, self())
    assert is_integer(os_pid)
    assert_receive {:stdout, ^os_pid, data}, 15_000
    assert data =~ "direct"
    assert_receive {:EXIT, ^pid, :normal}, 15_000
  end

  test "a process is given input, its output is read and its exit code reported" do
    {:ok, id} = start_interpreter()

    assert :ok = Jido.Harness.Process.send_input(id, "echo echo:one\n")
    assert :ok = Jido.Harness.Process.send_input(id, "echo echo:two\n")
    await_output(id, "echo:two")
    assert :ok = Jido.Harness.Process.send_input(id, "exit 3\n")

    assert {:ok, info} = Jido.Harness.Process.await(id, 15_000)
    assert info.state == :failed
    assert info.exit_status == 3
    assert output(id) =~ ~r/echo:one.*echo:two/s
  end

  test "input queued before a closed port's exit status preserves the failure code" do
    {:ok, id} = start_interpreter()
    assert :ok = Jido.Harness.Process.send_input(id, "echo echo:ready\n")
    await_output(id, "echo:ready")

    [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)
    driver = :sys.get_state(worker).exec_pid
    {:links, links} = Process.info(driver, :links)
    port = Enum.find(links, &is_port/1)
    assert is_port(port)

    # Control the scheduling so input reaches the driver before the exit
    # message, but the OS process ends before the driver writes that input.
    :erlang.suspend_process(driver)

    try do
      assert :ok = Jido.Harness.Process.send_input(id, "queued input\n")
      assert Port.command(port, "exit 7\n")
      assert await_port_exit(driver, port, 7)
    after
      :erlang.resume_process(driver)
    end

    assert {:ok, %{state: :failed, exit_status: 7}} = Jido.Harness.Process.await(id, 15_000)
  end

  test "the working directory and the environment reach the process" do
    cwd = Path.join(System.tmp_dir!(), "harness port #{System.unique_integer([:positive])}")
    File.mkdir_p!(cwd)
    System.put_env("HARNESS_GONE", "still here")

    on_exit(fn ->
      System.delete_env("HARNESS_GONE")
      File.rm_rf(cwd)
    end)

    {:ok, id} = start_interpreter(cwd: cwd, env: %{"HARNESS_SET" => "a value", "HARNESS_GONE" => nil})

    {where, variables} =
      if windows?(),
        do: {"cd\n", "echo [%HARNESS_SET%] [%HARNESS_GONE%]\n"},
        else: {"pwd\n", "echo [$HARNESS_SET] [$HARNESS_GONE]\n"}

    assert :ok = Jido.Harness.Process.send_input(id, where <> variables <> "exit 0\n")
    assert {:ok, %{state: :exited, exit_status: 0}} = Jido.Harness.Process.await(id, 15_000)

    assert output(id) =~ Path.basename(cwd)
    assert output(id) =~ "[a value]"
    refute output(id) =~ "still here"
  end

  test "arguments reach the process as they are, spaces included" do
    argv =
      if windows?(),
        do: ["/d", "/c", "echo", "an argument", "two"],
        else: ["-c", ~S(printf '"%s" %s' "$1" "$2"), "sh", "an argument", "two"]

    {:ok, id} = Jido.Harness.Process.start(%{executable: interpreter(), argv: argv})

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 15_000)
    assert output(id) =~ ~s("an argument" two)
  end

  test "a running process is stopped when it is killed" do
    {:ok, id} = start_interpreter()
    assert :ok = Jido.Harness.Process.send_input(id, "echo echo:ready\n")
    await_output(id, "echo:ready")

    assert :ok = Jido.Harness.Process.kill(id)
    assert {:ok, info} = Jido.Harness.Process.await(id, 15_000)
    assert info.state == :cancelled
  end

  test "what a port cannot do is refused, not attempted" do
    {:ok, spec} = ProcessSpec.new(%{executable: interpreter(), pty: true})
    assert {:error, %Jido.Harness.Error{}} = PortDriver.start(spec, self())
    assert {:error, :unsupported} = PortDriver.send_input(self(), :eof)
  end

  test "an executable that is not there is an error" do
    assert {:ok, id} = Jido.Harness.Process.start(%{executable: Path.join(System.tmp_dir!(), "no-such-program")})
    assert {:ok, %{state: :failed}} = Jido.Harness.Process.await(id, 5_000)
  end

  test "on Windows a batch file is given to the command interpreter, quoted" do
    assert {:ok, {:spawn, line}} =
             PortDriver.command({:win32, :nt}, "C:/Program Files/npm/agent.CMD", ["--flag", "a b"])

    assert to_string(line) =~ ~S(/d /s /c ""C:\Program Files\npm\agent.CMD" "--flag" "a b"")

    assert {:ok, {:spawn_executable, ~c"C:/bin/agent.exe"}} =
             PortDriver.command({:win32, :nt}, "C:/bin/agent.exe", ["x"])

    assert {:ok, {:spawn_executable, ~c"/bin/agent.cmd"}} =
             PortDriver.command({:unix, :linux}, "/bin/agent.cmd", [])

    for argument <- [~s(say "hi"), "100%", "two\nlines"] do
      assert {:error, _reason} = PortDriver.command({:win32, :nt}, "C:/agent.cmd", [argument])
    end
  end

  test "on Windows a process is ended with the processes it started" do
    assert {executable, ["/PID", "42", "/T", "/F"]} = PortDriver.kill_command({:win32, :nt}, 42, :sigint)
    assert executable =~ "taskkill"
    assert {_kill, ["-s", "TERM", "42"]} = PortDriver.kill_command({:unix, :linux}, 42, :sigterm)
  end

  test "signals go nowhere for an ended process and report failures otherwise" do
    assert :ok = PortDriver.signal(0, :sigterm)
    assert {:error, {:signal_failed, :sigint, :no_os_pid}} = PortDriver.signal(self(), :sigint)

    unless windows?() do
      assert {:error, {:signal_failed, 15, status, _output}} = PortDriver.signal(2_000_000_000, 15)
      assert status != 0
    end
  end

  test "input is refused once there is no driver process" do
    assert {:error, :not_running} = PortDriver.send_input(nil, "data")
  end

  test "a working directory that is gone is refused before the port opens" do
    {:ok, spec} = ProcessSpec.new(%{executable: interpreter()})
    gone = Path.join(System.tmp_dir!(), "jido-harness-port-gone-#{System.unique_integer([:positive])}")

    assert {:error, %Jido.Harness.Error{category: :validation, details: %{cwd: ^gone}}} =
             PortDriver.start(%{spec | cwd: gone}, self())
  end

  test "a port the runtime refuses to open is a start error" do
    {:ok, spec} = ProcessSpec.new(%{executable: interpreter(), env: %{"NAME=WITH=EQUALS" => "x"}})

    assert {:error, %ArgumentError{}} = PortDriver.start(spec, self())
  end

  test "replacement mode leaves only the given environment" do
    if windows?(), do: :ok, else: assert_replacement_environment()
  end

  defp assert_replacement_environment do
    System.put_env("HARNESS_AMBIENT", "ambient")
    on_exit(fn -> System.delete_env("HARNESS_AMBIENT") end)

    {:ok, id} =
      Jido.Harness.Process.start(%{
        executable: interpreter(),
        argv: ["-c", ~S(printf '[%s][%s]' "$HARNESS_AMBIENT" "$HARNESS_GIVEN")],
        env: %{"HARNESS_GIVEN" => "given"},
        env_mode: :replace
      })

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 15_000)
    assert output(id) == "[][given]"
  end

  defp start_interpreter(options \\ []) do
    argv = if windows?(), do: ["/d", "/q"], else: []
    Jido.Harness.Process.start(Map.merge(%{executable: interpreter(), argv: argv}, Map.new(options)))
  end

  defp interpreter, do: if(windows?(), do: System.get_env("ComSpec") || "cmd.exe", else: "sh")
  defp windows?, do: match?({:win32, _name}, :os.type())

  defp output(id) do
    {:ok, signals} = Jido.Harness.Process.replay(id)

    signals
    |> Enum.filter(&(Signal.kind(&1) == :process_stdout))
    |> Enum.map_join(&SignalFactory.process_data/1)
  end

  defp await_output(id, text, attempts \\ 200)

  defp await_output(id, text, 0) do
    flunk(
      "no #{inspect(text)} in #{inspect(Jido.Harness.Process.replay(id))} of #{inspect(Jido.Harness.Process.info(id))}"
    )
  end

  defp await_output(id, text, attempts) do
    if output(id) =~ text do
      :ok
    else
      Process.sleep(50)
      await_output(id, text, attempts - 1)
    end
  end

  defp await_port_exit(driver, port, code, attempts \\ 200)
  defp await_port_exit(_driver, _port, _code, 0), do: false

  defp await_port_exit(driver, port, code, attempts) do
    {:messages, messages} = Process.info(driver, :messages)

    if {port, {:exit_status, code}} in messages do
      true
    else
      Process.sleep(10)
      await_port_exit(driver, port, code, attempts - 1)
    end
  end

  defp restore(key, nil), do: Application.delete_env(:jido_harness, key)
  defp restore(key, value), do: Application.put_env(:jido_harness, key, value)
end
