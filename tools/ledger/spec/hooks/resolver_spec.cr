require "../spec_helper"

# A pid whose process has exited and been reaped.
private def exited_pid : Int64
  process = Process.new("/bin/echo", args: ["-n"], output: Process::Redirect::Close)
  process.wait
  process.pid.to_i64
end

# Runs the block with every PID read the resolver makes passed to fake, along
# with the real reader.
private def with_pid_reader(fake : Proc(Int64, Proc(Int64, Int64?), Int64?), &)
  reader = GalaxyLedger::Hooks::Resolver.pid_reader
  GalaxyLedger::Hooks::Resolver.pid_reader = ->(pid : Int64) { fake.call(pid, reader) }
  begin
    yield
  ensure
    GalaxyLedger::Hooks::Resolver.pid_reader = reader
  end
end

describe GalaxyLedger::Hooks::Resolver do
  describe ".resolve_session" do
    describe "resolution tiers" do
      it "resolves by env var (tier 1)" do
        session_id = "resolver-env-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)
        # Register env var mapping
        GalaxyLedger::Database.register_session_identifier(ledger_id, "env-durable-#{session_id}")

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64, # unregistered PID
          env_session_id: "env-durable-#{session_id}",
          stdin_session_id: "different-hook-id",
        )

        result.should eq(ledger_id)
      end

      it "resolves env var before PID when both match different sessions" do
        # Session A: registered with env var
        session_a_id = "resolver-tier-a-#{rand(100000)}"
        env_id = "resolver-tier-env-#{rand(100000)}"
        ledger_a = GalaxyLedger::Database.create_session(session_a_id)
        GalaxyLedger::Database.register_session_identifier(ledger_a, env_id)

        # Session B: registered with PID (stale)
        session_b_id = "resolver-tier-b-#{rand(100000)}"
        ledger_b = GalaxyLedger::Database.create_session(session_b_id, claude_pid: 50000_i64)

        # Resolve: env var should win over PID
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50000_i64,
          env_session_id: env_id,
          stdin_session_id: "some-hook-id",
        )

        result.should eq(ledger_a)
      end

      it "resolves by PID for a claude filed apart from the session its env var names" do
        root_id = "resolver-apart-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50001_i64)
        nested = GalaxyLedger::Database.create_session("resolver-apart-nested-#{rand(100000)}", claude_pid: 50002_i64)
        GalaxyLedger::Database.merge_session_context(nested, "inherited_session_id", root_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50002_i64,
          env_session_id: root_id,
          stdin_session_id: "resolver-apart-cleared",
        )

        result.should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier("resolver-apart-cleared").should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier(root_id).should eq(root)
      end

      it "resolves env var before a stale PID filed apart from a different session" do
        # A dead nested claude's pid, reused by a claude in another session.
        other = GalaxyLedger::Database.create_session("resolver-other-#{rand(100000)}")
        stale = GalaxyLedger::Database.create_session("resolver-stale-#{rand(100000)}", claude_pid: 50003_i64)
        GalaxyLedger::Database.merge_session_context(stale, "inherited_session_id", "some-other-root")

        env_id = "resolver-other-env-#{rand(100000)}"
        GalaxyLedger::Database.register_session_identifier(other, env_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50003_i64,
          env_session_id: env_id,
          stdin_session_id: "resolver-other-hook",
        )

        result.should eq(other)
        GalaxyLedger::Database.resolve_claude_pid(50003_i64).should eq(other)
      end

      it "resolves nothing when the note of a PID's session can't be read" do
        root_id = "resolver-unread-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50005_i64)
        nested = GalaxyLedger::Database.create_session("resolver-unread-nested-#{rand(100000)}", claude_pid: 50006_i64)
        # A note of the wrong type fails its read, as a locked database would.
        GalaxyLedger::Database.open do |db|
          db.exec("UPDATE ledger_sessions SET context = json_set(context, '$.inherited_session_id', 5) WHERE id = ?", nested)
        end

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50006_i64,
          env_session_id: root_id,
          stdin_session_id: "resolver-unread-hook",
        )

        result.should be_nil
        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([50005_i64])
        GalaxyLedger::Database.resolve_claude_pid(50006_i64).should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier("resolver-unread-hook").should be_nil
      end

      it "resolves nothing when the PID lookup fails beside a running claude filed apart, and the hook's id is new" do
        root_id = "resolver-pidfail-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50010_i64)
        with_fake_claude do |nested_pid|
          GalaxyLedger::Database.create_session(
            "resolver-pidfail-nested-#{rand(100000)}",
            claude_pid: nested_pid,
            context: {"inherited_session_id" => root_id}.to_json,
          )
          unreadable_pid(nested_pid)

          result = GalaxyLedger::Hooks::Resolver.resolve_session(
            claude_pid: nested_pid,
            env_session_id: root_id,
            stdin_session_id: "resolver-pidfail-cleared",
          )

          result.should be_nil
        end
        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([50010_i64])
        GalaxyLedger::Database.resolve_session_identifier("resolver-pidfail-cleared").should be_nil
      end

      it "still resolves the env var's session when the PID lookup fails and every claude filed apart from it has exited" do
        root_id = "resolver-pidfail-exited-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50016_i64)
        GalaxyLedger::Database.create_session(
          "resolver-pidfail-exited-nested-#{rand(100000)}",
          claude_pid: exited_pid,
          context: {"inherited_session_id" => root_id}.to_json,
        )
        unreadable_pid(50016_i64)

        # The root's /clear, under an id the ledger hasn't seen yet.
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50016_i64,
          env_session_id: root_id,
          stdin_session_id: "resolver-pidfail-exited-cleared",
        )

        result.should eq(root)
        GalaxyLedger::Database.resolve_session_identifier("resolver-pidfail-exited-cleared").should eq(root)
      end

      it "reads the PID again when its lookup fails once" do
        root_id = "resolver-pidretry-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50017_i64)
        with_fake_claude do |nested_pid|
          nested = GalaxyLedger::Database.create_session(
            "resolver-pidretry-nested-#{rand(100000)}",
            claude_pid: nested_pid,
            context: {"inherited_session_id" => root_id}.to_json,
          )

          reads = 0
          result = with_pid_reader(->(pid : Int64, reader : Proc(Int64, Int64?)) : Int64? {
            reads += 1
            raise "database is locked" if reads == 1
            reader.call(pid)
          }) do
            GalaxyLedger::Hooks::Resolver.resolve_session(
              claude_pid: nested_pid,
              env_session_id: root_id,
              stdin_session_id: "resolver-pidretry-cleared",
            )
          end

          result.should eq(nested)
          reads.should eq(2)
          GalaxyLedger::Database.resolve_session_identifier("resolver-pidretry-cleared").should eq(nested)
        end
        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([50017_i64])
      end

      it "gives the PID read up after its retries" do
        root_id = "resolver-pidretry-give-up-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50018_i64)

        reads = 0
        result = with_pid_reader(->(_pid : Int64, _reader : Proc(Int64, Int64?)) : Int64? {
          reads += 1
          raise "database is locked"
        }) do
          GalaxyLedger::Hooks::Resolver.resolve_session(
            claude_pid: 50018_i64,
            env_session_id: root_id,
            stdin_session_id: root_id,
          )
        end

        result.should eq(root)
        reads.should eq(GalaxyLedger::Hooks::Resolver::PID_READ_RETRIES.size + 1)
      end

      it "resolves a hook's own id to the claude filed apart when the PID lookup fails" do
        root_id = "resolver-pidfail-own-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50012_i64)
        nested_id = "resolver-pidfail-own-nested-#{rand(100000)}"
        nested = GalaxyLedger::Database.create_session(
          nested_id,
          claude_pid: 50013_i64,
          context: {"inherited_session_id" => root_id}.to_json,
        )
        unreadable_pid(50013_i64)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50013_i64,
          env_session_id: root_id,
          stdin_session_id: nested_id,
        )

        result.should eq(nested)
        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.session_pids(root).should eq([50012_i64])
      end

      it "still resolves the env var's session when the PID lookup fails and nothing was filed apart from it" do
        root_id = "resolver-pidfail-alone-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50014_i64)
        unreadable_pid(50014_i64)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50014_i64,
          env_session_id: root_id,
          stdin_session_id: "resolver-pidfail-alone-cleared",
        )

        result.should eq(root)
        GalaxyLedger::Database.resolve_session_identifier("resolver-pidfail-alone-cleared").should eq(root)
      end

      it "still resolves the env var's session for its own ids when the PID lookup fails beside a running claude filed apart" do
        root_id = "resolver-pidfail-root-own-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id, claude_pid: 50015_i64)
        GalaxyLedger::Database.register_session_identifier(root, "resolver-pidfail-root-own-cleared")
        with_fake_claude do |nested_pid|
          GalaxyLedger::Database.create_session(
            "resolver-pidfail-root-own-nested-#{rand(100000)}",
            claude_pid: nested_pid,
            context: {"inherited_session_id" => root_id}.to_json,
          )
          unreadable_pid(50015_i64)

          [root_id, "resolver-pidfail-root-own-cleared"].each do |own_id|
            GalaxyLedger::Hooks::Resolver.resolve_session(
              claude_pid: 50015_i64,
              env_session_id: root_id,
              stdin_session_id: own_id,
            ).should eq(root)
          end
        end
      end

      it "resolves by PID (tier 2) when env var fails" do
        session_id = "resolver-pid-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id, claude_pid: 12345_i64)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 12345_i64,
          env_session_id: "no-match-env-id",
          stdin_session_id: "different-hook-id",
        )

        result.should eq(ledger_id)
      end

      it "resolves by hook session_id (tier 3) when env var and PID fail" do
        session_id = "resolver-hook-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64, # unregistered PID
          env_session_id: "no-match-env-id",
          stdin_session_id: session_id,
        )

        result.should eq(ledger_id)
      end

      it "returns nil when all tiers fail and create_if_missing is false" do
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64,
          env_session_id: "no-match",
          stdin_session_id: "also-no-match",
          create_if_missing: false,
        )

        result.should be_nil
      end
    end

    describe "create_if_missing" do
      it "creates a new session when all tiers fail" do
        hook_session_id = "resolver-create-#{rand(100000)}"

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 88888_i64,
          env_session_id: "env-for-create",
          stdin_session_id: hook_session_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        result.should_not be_nil
        result.not_nil!.should be > 0

        # Verify the session was created with the hook session_id as current
        session = GalaxyLedger::Database.get_session_by_id(result.not_nil!)
        session.should_not be_nil
        session.not_nil!.current_session_identifier.should eq(hook_session_id)
      end

      it "uses hook session_id (not env var) as current_session_identifier" do
        hook_session_id = "resolver-current-#{rand(100000)}"
        env_id = "resolver-env-durable-#{rand(100000)}"

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 77777_i64,
          env_session_id: env_id,
          stdin_session_id: hook_session_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        session = GalaxyLedger::Database.get_session_by_id(result.not_nil!)
        session.not_nil!.current_session_identifier.should eq(hook_session_id)
      end

      it "does not create when stdin_session_id is nil" do
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 66666_i64,
          env_session_id: "env-only",
          stdin_session_id: nil,
          create_if_missing: true,
        )

        result.should be_nil
      end

      it "does not create when stdin_session_id is empty" do
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 55555_i64,
          env_session_id: "env-only",
          stdin_session_id: "",
          create_if_missing: true,
        )

        result.should be_nil
      end
    end

    describe "mapping registration" do
      it "registers all three mappings after env var resolution" do
        session_id = "resolver-reg-env-#{rand(100000)}"
        env_id = session_id # env var matches the original session_id
        hook_id = "resolver-reg-hook-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)

        GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 33333_i64, # new PID
          env_session_id: env_id,
          stdin_session_id: hook_id,
        )

        # New PID should be registered
        GalaxyLedger::Database.resolve_claude_pid(33333_i64).should eq(ledger_id)
        # Hook session_id should be registered
        GalaxyLedger::Database.resolve_session_identifier(hook_id).should eq(ledger_id)
      end

      it "registers all three mappings after PID resolution" do
        session_id = "resolver-reg-pid-#{rand(100000)}"
        env_id = "resolver-reg-env-#{rand(100000)}"
        hook_id = "resolver-reg-hook-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id, claude_pid: 44444_i64)

        GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 44444_i64,
          env_session_id: env_id,
          stdin_session_id: hook_id,
        )

        # Env var should now be registered
        GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
        # Hook session_id should be registered
        GalaxyLedger::Database.resolve_session_identifier(hook_id).should eq(ledger_id)
        # PID still resolves
        GalaxyLedger::Database.resolve_claude_pid(44444_i64).should eq(ledger_id)
      end

      it "leaves the env var with its session when resolving a claude filed apart" do
        root_id = "resolver-reg-apart-root-#{rand(100000)}"
        root = GalaxyLedger::Database.create_session(root_id)
        nested = GalaxyLedger::Database.create_session("resolver-reg-apart-nested-#{rand(100000)}", claude_pid: 50004_i64)
        GalaxyLedger::Database.merge_session_context(nested, "inherited_session_id", root_id)

        GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50004_i64,
          env_session_id: root_id,
          stdin_session_id: "resolver-reg-apart-hook",
        )

        GalaxyLedger::Database.resolve_session_identifier(root_id).should eq(root)
        GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
        GalaxyLedger::Database.resolve_claude_pid(50004_i64).should eq(nested)
      end

      it "never registers the env var against a session filed apart from it, when the env var resolves nowhere" do
        # The env var's own lookup failed, so only the PID finds a session.
        env_id = "resolver-reg-unresolved-env-#{rand(100000)}"
        nested = GalaxyLedger::Database.create_session(
          "resolver-reg-unresolved-nested-#{rand(100000)}",
          claude_pid: 50007_i64,
          context: {"inherited_session_id" => env_id}.to_json,
        )

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50007_i64,
          env_session_id: env_id,
          stdin_session_id: "resolver-reg-unresolved-hook",
        )

        result.should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier(env_id).should be_nil
        GalaxyLedger::Database.resolve_session_identifier("resolver-reg-unresolved-hook").should eq(nested)
      end

      it "registers no env var against a PID's session whose note can't be read, when the env var resolves nowhere" do
        env_id = "resolver-reg-unread-env-#{rand(100000)}"
        nested = GalaxyLedger::Database.create_session(
          "resolver-reg-unread-nested-#{rand(100000)}",
          claude_pid: 50009_i64,
          context: {"inherited_session_id" => 5}.to_json,
        )

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50009_i64,
          env_session_id: env_id,
          stdin_session_id: "resolver-reg-unread-hook",
        )

        result.should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier(env_id).should be_nil
      end

      it "never registers the env var against a session filed apart from it, found by hook session_id" do
        env_id = "resolver-reg-tier3-env-#{rand(100000)}"
        nested_id = "resolver-reg-tier3-nested-#{rand(100000)}"
        nested = GalaxyLedger::Database.create_session(nested_id, context: {"inherited_session_id" => env_id}.to_json)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50008_i64, # unregistered PID
          env_session_id: env_id,
          stdin_session_id: nested_id,
        )

        result.should eq(nested)
        GalaxyLedger::Database.resolve_session_identifier(env_id).should be_nil
      end

      it "registers all three mappings after creation" do
        env_id = "resolver-reg3-env-#{rand(100000)}"
        hook_id = "resolver-reg3-hook-#{rand(100000)}"

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 22222_i64,
          env_session_id: env_id,
          stdin_session_id: hook_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        ledger_id = result.not_nil!

        # All three should resolve
        GalaxyLedger::Database.resolve_claude_pid(22222_i64).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(hook_id).should eq(ledger_id)
      end
    end

    describe "stale PID cleanup" do
      it "re-registers PID to env var's session when PID was stale" do
        # Session A: correct session, registered with env var
        session_a_id = "stale-cleanup-a-#{rand(100000)}"
        env_id = "stale-cleanup-env-#{rand(100000)}"
        ledger_a = GalaxyLedger::Database.create_session(session_a_id)
        GalaxyLedger::Database.register_session_identifier(ledger_a, env_id)

        # Session B: stale session, registered with PID 50000
        session_b_id = "stale-cleanup-b-#{rand(100000)}"
        GalaxyLedger::Database.create_session(session_b_id, claude_pid: 50000_i64)

        # Resolve: env var should win, PID should be remapped to session A
        GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 50000_i64,
          env_session_id: env_id,
          stdin_session_id: "some-hook-id",
        )

        # PID should now map to session A (not B)
        GalaxyLedger::Database.resolve_claude_pid(50000_i64).should eq(ledger_a)
      end
    end

    describe "env var edge cases" do
      it "skips env var when nil" do
        session_id = "resolver-noenv-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64,
          env_session_id: nil,
          stdin_session_id: session_id,
        )

        result.should eq(ledger_id)
      end

      it "skips env var when empty string" do
        session_id = "resolver-emptyenv-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64,
          env_session_id: "",
          stdin_session_id: session_id,
        )

        result.should eq(ledger_id)
      end

      it "does not register env var mapping when env var is nil" do
        hook_id = "resolver-nilenv-#{rand(100000)}"

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 11111_i64,
          env_session_id: nil,
          stdin_session_id: hook_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        ledger_id = result.not_nil!

        # PID and hook_id should resolve, but there's no env var to check
        GalaxyLedger::Database.resolve_claude_pid(11111_i64).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(hook_id).should eq(ledger_id)
      end
    end

    describe "resume continuity scenario" do
      it "maintains session continuity across resume (new PID, new hook session_id, same env var)" do
        # Initial session
        original_hook_id = "resume-original-#{rand(100000)}"
        env_id = "resume-durable-#{rand(100000)}"

        original_ledger_id = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 10001_i64,
          env_session_id: env_id,
          stdin_session_id: original_hook_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )
        original_ledger_id.should_not be_nil

        # Resume: new PID, new hook session_id, same env var
        resumed_hook_id = "resume-forked-#{rand(100000)}"

        resumed_ledger_id = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 10002_i64,             # new process
          env_session_id: env_id,            # same durable identity
          stdin_session_id: resumed_hook_id, # Claude forked to new UUID
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        # Should resolve to the SAME session
        resumed_ledger_id.should eq(original_ledger_id)

        # New PID and new hook session_id should now map to the same session
        GalaxyLedger::Database.resolve_claude_pid(10002_i64).should eq(original_ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(resumed_hook_id).should eq(original_ledger_id)
      end

      it "maintains continuity across resume + /clear" do
        env_id = "resume-clear-durable-#{rand(100000)}"
        hook_id_1 = "resume-clear-h1-#{rand(100000)}"
        pid_1 = 20001_i64

        # Initial session
        ledger_id = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: pid_1,
          env_session_id: env_id,
          stdin_session_id: hook_id_1,
          create_if_missing: true,
          cwd: "/tmp/test",
        ).not_nil!

        # /clear: same PID, new hook session_id
        hook_id_2 = "resume-clear-h2-#{rand(100000)}"
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: pid_1,
          env_session_id: env_id,
          stdin_session_id: hook_id_2,
        )
        result.should eq(ledger_id)

        # Resume: new PID, new hook session_id, same env var
        pid_2 = 20002_i64
        hook_id_3 = "resume-clear-h3-#{rand(100000)}"
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: pid_2,
          env_session_id: env_id,
          stdin_session_id: hook_id_3,
          create_if_missing: true,
          cwd: "/tmp/test",
        )
        result.should eq(ledger_id)

        # /clear in resumed session: same PID (pid_2), new hook session_id
        hook_id_4 = "resume-clear-h4-#{rand(100000)}"
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: pid_2,
          env_session_id: env_id,
          stdin_session_id: hook_id_4,
        )
        result.should eq(ledger_id)

        # All four hook IDs, both PIDs, and env var should resolve to the same session
        GalaxyLedger::Database.resolve_session_identifier(hook_id_1).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(hook_id_2).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(hook_id_3).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(hook_id_4).should eq(ledger_id)
        GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
        GalaxyLedger::Database.resolve_claude_pid(pid_1).should eq(ledger_id)
        GalaxyLedger::Database.resolve_claude_pid(pid_2).should eq(ledger_id)
      end
    end

    describe "no env var scenario (no claude-persona)" do
      it "behaves like 2-tier resolution when env var is nil" do
        session_id = "no-persona-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id, claude_pid: 30001_i64)

        # PID resolves
        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 30001_i64,
          env_session_id: nil,
          stdin_session_id: "some-hook-id",
        )
        result.should eq(ledger_id)
      end

      it "falls through to hook session_id when env var is nil and PID fails" do
        session_id = "no-persona-fallback-#{rand(100000)}"
        ledger_id = GalaxyLedger::Database.create_session(session_id)

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 99999_i64,
          env_session_id: nil,
          stdin_session_id: session_id,
        )
        result.should eq(ledger_id)
      end

      it "creates session when env var is nil and nothing resolves" do
        hook_id = "no-persona-create-#{rand(100000)}"

        result = GalaxyLedger::Hooks::Resolver.resolve_session(
          claude_pid: 40001_i64,
          env_session_id: nil,
          stdin_session_id: hook_id,
          create_if_missing: true,
          cwd: "/tmp/test",
        )

        result.should_not be_nil
        result.not_nil!.should be > 0

        session = GalaxyLedger::Database.get_session_by_id(result.not_nil!)
        session.not_nil!.current_session_identifier.should eq(hook_id)
      end
    end
  end

  describe "ENV_SESSION_ID_KEY" do
    it "is CLAUDE_CLI_SESSION_ID" do
      GalaxyLedger::Hooks::Resolver::ENV_SESSION_ID_KEY.should eq("CLAUDE_CLI_SESSION_ID")
    end
  end
end
