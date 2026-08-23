defmodule Crank.Check.BlacklistTest do
  use ExUnit.Case, async: true

  alias Crank.Check.Blacklist

  describe "match_call/1 — direct module matchers" do
    test "matches Repo.insert!/1" do
      ast = quote do: Repo.insert!(record)
      assert {:violation, "CRANK_PURITY_001", message, doc_url} = Blacklist.match_call(ast)
      assert message =~ "Repo.*"
      assert String.starts_with?(doc_url, "https://hexdocs.pm/crank/")
    end

    # Phoenix-style projects place the Repo under the app namespace
    # (`MyApp.Repo`). The static matcher matches on the terminal segment
    # so the call is caught regardless of how the user namespaces it.
    # Codex review #3 (2026-05-06) surfaced that without this rule the
    # static layer missed every Phoenix-convention call site.
    test "matches MyApp.Repo.insert!/1 (terminal-segment match)" do
      ast = quote do: MyApp.Repo.insert!(record)
      assert {:violation, "CRANK_PURITY_001", _, _} = Blacklist.match_call(ast)
    end

    test "matches deeply-nested OtherApp.Persistence.Repo.all/1" do
      ast = quote do: OtherApp.Persistence.Repo.all(query)
      assert {:violation, "CRANK_PURITY_001", _, _} = Blacklist.match_call(ast)
    end

    test "matches MyApp.Mailer.deliver/1 (terminal-segment match)" do
      ast = quote do: MyApp.Mailer.deliver(message)
      assert {:violation, "CRANK_PURITY_001", _, _} = Blacklist.match_call(ast)
    end

    test "does not match Repository (similar name; not on list)" do
      ast = quote do: Repository.fetch(id)
      assert Blacklist.match_call(ast) == nil
    end

    test "does not match MyApp.Repository (terminal segment is Repository, not Repo)" do
      ast = quote do: MyApp.Repository.fetch(id)
      assert Blacklist.match_call(ast) == nil
    end

    test "does not match Repo.SubModule.foo (`SubModule` is the terminal, not `Repo`)" do
      ast = quote do: Repo.SubModule.foo()
      assert Blacklist.match_call(ast) == nil
    end
  end

  describe "match_call/1 — prefix matchers" do
    test "matches Ecto.Query.from/2" do
      ast = quote do: Ecto.Query.from(u in User, where: u.active)
      assert {:violation, "CRANK_PURITY_001", _, _} = Blacklist.match_call(ast)
    end

    test "matches Logger.info/1" do
      ast = quote do: Logger.info("hello")
      assert {:violation, "CRANK_PURITY_003", _, _} = Blacklist.match_call(ast)
    end

    test "matches File.read!/1" do
      ast = quote do: File.read!("config.json")
      assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
    end
  end

  describe "match_call/1 — Erlang module matchers" do
    test "matches :rand.uniform/0" do
      ast = quote do: :rand.uniform()
      assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
    end

    test "matches :ets.lookup/2" do
      ast = quote do: :ets.lookup(:my_table, :key)
      assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
    end

    test "matches :persistent_term.get/1" do
      ast = quote do: :persistent_term.get(:key)
      assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
    end
  end

  describe "match_call/1 — exact MFA matchers" do
    test "matches DateTime.utc_now/0" do
      ast = quote do: DateTime.utc_now()
      assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
    end

    test "matches DateTime.utc_now/1" do
      ast = quote do: DateTime.utc_now(:second)
      assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
    end

    test "does not match DateTime.from_iso8601/1 (not on list)" do
      ast = quote do: DateTime.from_iso8601("2026-05-04T12:00:00Z")
      assert Blacklist.match_call(ast) == nil
    end
  end

  describe "match_call/1 — any-arity matchers" do
    test "matches Process.put/2" do
      ast = quote do: Process.put(:key, :value)
      assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
    end

    test "matches Process.get_keys/0 and raw process-dictionary BIFs" do
      calls = [
        quote(do: Process.get_keys()),
        quote(do: :erlang.put(:key, :value)),
        quote(do: :erlang.get()),
        quote(do: :erlang.get(:key)),
        quote(do: :erlang.get_keys()),
        quote(do: :erlang.get_keys(:value)),
        quote(do: :erlang.erase()),
        quote(do: :erlang.erase(:key)),
        quote(do: Process.info(self())),
        quote(do: Process.info(self(), :status)),
        quote(do: :erlang.process_info(self())),
        quote(do: :erlang.process_info(self(), :status)),
        quote(do: Process.group_leader()),
        quote(do: Process.group_leader(self(), self())),
        quote(do: :erlang.group_leader()),
        quote(do: :erlang.group_leader(self(), self()))
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
      end
    end

    test "matches local, explicit Kernel, and raw Erlang identity calls" do
      calls = [
        quote(do: make_ref()),
        quote(do: Kernel.make_ref()),
        quote(do: self()),
        quote(do: Kernel.self()),
        quote(do: node()),
        quote(do: node(self())),
        quote(do: Kernel.node()),
        quote(do: Kernel.node(self())),
        quote(do: :erlang.make_ref()),
        quote(do: :erlang.self()),
        quote(do: :erlang.node()),
        quote(do: :erlang.node(self()))
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
      end
    end

    test "matches process-registry and VM ambient state calls" do
      calls = [
        quote(do: Process.alive?(self())),
        quote(do: Process.list()),
        quote(do: Process.registered()),
        quote(do: Process.whereis(:worker)),
        quote(do: Process.register(self(), :worker)),
        quote(do: Process.unregister(:worker)),
        quote(do: Process.flag(:priority, :normal)),
        quote(do: :erlang.is_process_alive(self())),
        quote(do: :erlang.processes()),
        quote(do: :erlang.registered()),
        quote(do: :erlang.whereis(:worker)),
        quote(do: :erlang.register(:worker, self())),
        quote(do: :erlang.unregister(:worker)),
        quote(do: :erlang.process_flag(self(), :priority, :normal)),
        quote(do: :erlang.system_info(:process_count)),
        quote(do: :erlang.memory(:total)),
        quote(do: :erlang.statistics(:run_queue))
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
      end
    end

    test "matches application configuration mutations" do
      calls = [
        quote(do: Application.put_env(:app, :key, :value)),
        quote(do: Application.delete_env(:app, :key)),
        quote(do: :application.set_env(:app, :key, :value)),
        quote(do: :application.unset_env(:app, :key))
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
      end
    end

    test "matches String.to_atom/1" do
      ast = quote do: String.to_atom("foo")
      assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
    end

    test "matches System time offsets and unique integers at every public arity" do
      calls = [
        quote(do: System.time_offset()),
        quote(do: System.time_offset(:millisecond)),
        quote(do: System.unique_integer()),
        quote(do: System.unique_integer([:positive])),
        quote(do: :erlang.time_offset()),
        quote(do: :erlang.time_offset(:millisecond))
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
      end

      assert Blacklist.match_call(quote(do: System.convert_time_unit(1, :second, :millisecond))) ==
               nil
    end

    test "matches cryptographic entropy without rejecting deterministic crypto" do
      assert {:violation, "CRANK_PURITY_004", _, _} =
               Blacklist.match_call(quote(do: :crypto.strong_rand_bytes(16)))

      assert Blacklist.match_call(quote(do: :crypto.hash(:sha256, "payload"))) == nil

      assert Blacklist.match_call(quote(do: :crypto.mac(:hmac, :sha256, "key", "payload"))) == nil
    end

    test "matches every direct process communication and topology family" do
      receive_ast =
        quote do
          receive do
            :message -> :ok
          after
            0 -> :timeout
          end
        end

      calls = [
        quote(do: send(self(), :message)),
        quote(do: Kernel.send(self(), :message)),
        quote(do: Process.send(self(), :message, [])),
        quote(do: spawn(fn -> :ok end)),
        quote(do: Kernel.spawn(fn -> :ok end)),
        quote(do: Process.spawn(fn -> :ok end, [])),
        quote(do: spawn_link(fn -> :ok end)),
        quote(do: spawn_monitor(fn -> :ok end)),
        quote(do: Process.monitor(self())),
        quote(do: Process.demonitor(make_ref())),
        quote(do: Process.link(self())),
        quote(do: Process.unlink(self())),
        quote(do: Process.exit(self(), :normal)),
        quote(do: Process.send_after(self(), :message, 1)),
        quote(do: Process.read_timer(make_ref())),
        quote(do: Process.cancel_timer(make_ref())),
        quote(do: Process.unalias(make_ref())),
        quote(do: Process.sleep(0)),
        quote(do: Process.hibernate(Kernel, :self, [])),
        quote(do: :erlang.send(self(), :message)),
        quote(do: :erlang.spawn(fn -> :ok end)),
        quote(do: :erlang.spawn_link(fn -> :ok end)),
        quote(do: :erlang.spawn_monitor(fn -> :ok end)),
        quote(do: :erlang.spawn_opt(fn -> :ok end, [])),
        quote(do: :erlang.monitor(:process, self())),
        quote(do: :erlang.demonitor(make_ref())),
        quote(do: :erlang.link(self())),
        quote(do: :erlang.unlink(self())),
        quote(do: :erlang.exit(self(), :normal)),
        quote(do: :erlang.send_after(1, self(), :message)),
        quote(do: :erlang.start_timer(1, self(), :message)),
        quote(do: :erlang.read_timer(make_ref())),
        quote(do: :erlang.cancel_timer(make_ref())),
        quote(do: :erlang.unalias(make_ref())),
        receive_ast
      ]

      for ast <- calls do
        assert {:violation, "CRANK_PURITY_005", _, _} = Blacklist.match_call(ast)
      end
    end

    test "classifies process aliases as identity and labels as ambient state" do
      for ast <- [
            quote(do: Process.alias()),
            quote(do: Process.alias([:reply])),
            quote(do: :erlang.alias()),
            quote(do: :erlang.alias([:reply]))
          ] do
        assert {:violation, "CRANK_PURITY_004", _, _} = Blacklist.match_call(ast)
      end

      assert {:violation, "CRANK_PURITY_006", _, _} =
               Blacklist.match_call(quote(do: Process.set_label(:domain_turn)))
    end

    test "does not classify deterministic callback exit/1 as process signalling" do
      assert Blacklist.match_call(quote(do: exit(:expected))) == nil
      assert Blacklist.match_call(quote(do: :erlang.exit(:expected))) == nil
    end

    test "matches node, port, and IO effects without rejecting pure IO conversion" do
      for ast <- [
            quote(do: Node.list()),
            quote(do: Node.alive?()),
            quote(do: Node.get_cookie()),
            quote(do: :erlang.nodes()),
            quote(do: :erlang.is_alive()),
            quote(do: Port.list()),
            quote(do: Port.info(port)),
            quote(do: :erlang.ports()),
            quote(do: :erlang.port_info(port)),
            quote(do: :erlang.port_call(port, 0)),
            quote(do: :erlang.port_call(port, 0, <<>>)),
            quote(do: :erlang.port_control(port, 0, <<>>)),
            quote(do: :erlang.port_get_data(port)),
            quote(do: :erlang.port_set_data(port, :data)),
            quote(do: IO.write("message")),
            # credo:disable-for-next-line Credo.Check.Warning.IoInspect
            quote(do: IO.inspect(value)),
            quote(do: :io.put_chars(:standard_io, "message"))
          ] do
        assert {:violation, "CRANK_PURITY_006", _, _} = Blacklist.match_call(ast)
      end

      for ast <- [
            quote(do: Node.connect(:peer@host)),
            quote(do: Node.spawn(:peer@host, fn -> :ok end)),
            quote(do: :erlang.disconnect_node(:peer@host)),
            quote(do: :erlang.monitor_node(:peer@host, true))
          ] do
        assert {:violation, "CRANK_PURITY_005", _, _} = Blacklist.match_call(ast)
      end

      for ast <- [
            quote(do: IO.iodata_to_binary(["a", "b"])),
            quote(do: IO.iodata_length(["a", "b"])),
            quote(do: IO.chardata_to_string(~c"ab"))
          ] do
        assert Blacklist.match_call(ast) == nil
      end

      assert Blacklist.match_call(quote(do: :erlang.port_to_list(port))) == nil
    end

    test "matches timer effects without rejecting duration conversion" do
      for ast <- [
            quote(do: :timer.tc(fn -> :ok end)),
            quote(do: :timer.sleep(0)),
            quote(do: :timer.apply_after(1, fn -> :ok end)),
            quote(do: :timer.apply_interval(1, fn -> :ok end)),
            quote(do: :timer.apply_repeatedly(1, fn -> :ok end)),
            quote(do: :timer.cancel(ref)),
            quote(do: :timer.exit_after(1, :timeout)),
            quote(do: :timer.kill_after(1)),
            quote(do: :timer.send_after(1, :message)),
            quote(do: :timer.send_interval(1, :message))
          ] do
        assert {:violation, code, _, _} = Blacklist.match_call(ast)
        assert code in ["CRANK_PURITY_004", "CRANK_PURITY_005"]
      end

      for ast <- [
            quote(do: :timer.hours(1)),
            quote(do: :timer.minutes(1)),
            quote(do: :timer.seconds(1)),
            quote(do: :timer.hms(1, 2, 3)),
            quote(do: :timer.now_diff({1, 2, 3}, {1, 2, 2}))
          ] do
        assert Blacklist.match_call(ast) == nil
      end
    end

    test "does not match String.to_existing_atom/1 (not on list — safe variant)" do
      ast = quote do: String.to_existing_atom("foo")
      assert Blacklist.match_call(ast) == nil
    end

    test "does not match String.split/2 (similar shape; pure)" do
      ast = quote do: String.split("hello world", " ")
      assert Blacklist.match_call(ast) == nil
    end
  end

  describe "match_call/1 — pure stdlib (no false positives)" do
    test "Map.put/3 passes" do
      ast = quote do: Map.put(memory, :key, :value)
      assert Blacklist.match_call(ast) == nil
    end

    test "Enum.map/2 passes" do
      ast = quote do: Enum.map([1, 2, 3], &(&1 * 2))
      assert Blacklist.match_call(ast) == nil
    end

    test "List.first/1 passes" do
      ast = quote do: List.first([1, 2, 3])
      assert Blacklist.match_call(ast) == nil
    end

    test "Integer.parse/1 passes" do
      ast = quote do: Integer.parse("42")
      assert Blacklist.match_call(ast) == nil
    end
  end

  describe "all/0 and count/0" do
    test "all/0 returns the full entry list" do
      assert is_list(Blacklist.all())
      assert length(Blacklist.all()) > 30
    end

    test "count/0 matches all/0 length" do
      assert Blacklist.count() == length(Blacklist.all())
    end
  end
end
