module GalaxyLedger
  module Hooks
    # Whether the `claude` that fired a hook is running inside a session the
    # ledger already tracks — a plugin hook's `claude -p`, an agent shelling
    # out to one.
    #
    # Such a process inherits the outer session's CLAUDE_CLI_SESSION_ID, which
    # OnStartup would read as a resume: the child's identifier and pid would
    # join the outer session, its prompt would open a turn that abandons the
    # outer session's live one, and its exit would record session:ended there.
    module NestedSession
      MAX_DEPTH = 32

      # The process Claude Code's daemon hosts each background session under
      # (2.1.292). The daemon is a child of whichever session first started
      # it, so a session it hosts is not nested in that one.
      WORKER_HOST = "claude bg-pty-host"

      record ProcessInfo, ppid : Int64, comm : String

      # Swappable so specs can describe a process tree without building one.
      class_property lookup : Proc(Int64, ProcessInfo?) = ->(pid : Int64) { NestedSession.process_info(pid) }
      class_property tracked : Proc(Int64, Bool) = ->(pid : Int64) { !Database.resolve_claude_pid(pid).nil? }

      def self.nested?(claude_pid : Int64 = Process.ppid.to_i64) : Bool
        # Every hook after a session's first lands here, so this is the path
        # that has to stay cheap: one lookup, no process walk.
        return false if tracked.call(claude_pid)

        info = lookup.call(claude_pid)
        return false unless info

        MAX_DEPTH.times do
          pid = info.ppid
          return false if pid <= 1

          info = lookup.call(pid)
          return false unless info
          return true if claude?(info.comm) && tracked.call(pid)
          return false if File.basename(info.comm) == WORKER_HOST
        end

        false
      end

      # Exact, not a substring, so a launcher such as `claude-persona` in the
      # ancestry is not taken for an outer session. Processes under the
      # daemon are titled `claude bg-…`.
      def self.claude?(comm : String) : Bool
        name = File.basename(comm)
        name == "claude" || name.starts_with?("claude bg-")
      end

      lib LibProc
        PROC_PIDT_SHORTBSDINFO = 13
        CTL_KERN               =  1
        KERN_PROCARGS2         = 49

        # struct proc_bsdshortinfo, from the macOS SDK's <sys/proc_info.h>.
        struct BSDShortInfo
          pid : UInt32
          ppid : UInt32
          pgid : UInt32
          status : UInt32
          comm : UInt8[16]
          flags : UInt32
          uid : UInt32
          gid : UInt32
          ruid : UInt32
          rgid : UInt32
          svuid : UInt32
          svgid : UInt32
          rfu : UInt32
        end

        fun proc_pidinfo(pid : Int32, flavor : Int32, arg : UInt64, buffer : Void*, buffersize : Int32) : Int32
        fun sysctl(name : Int32*, namelen : UInt32, oldp : Void*, oldlenp : LibC::SizeT*, newp : Void*, newlen : LibC::SizeT) : Int32
      end

      # `comm` is whatever path the process was executed by, so it can be a
      # bare name or a full path.
      def self.process_info(pid : Int64) : ProcessInfo?
        process_table_info(pid) || ps_info(pid)
      end

      # What `ps -o ppid=,comm=` prints, read without starting one; nil, for ps
      # to answer, on a gone process or another user's, whose argv only ps reads.
      def self.process_table_info(pid : Int64) : ProcessInfo?
        return nil unless 0 <= pid <= Int32::MAX

        info = LibProc::BSDShortInfo.new
        size = sizeof(LibProc::BSDShortInfo)
        read = LibProc.proc_pidinfo(pid.to_i32, LibProc::PROC_PIDT_SHORTBSDINFO, 0, pointerof(info), size)
        return nil unless read == size

        name = argv0(pid.to_i32)
        return nil unless name
        ProcessInfo.new(info.ppid.to_i64, name.strip)
      end

      # KERN_PROCARGS2 holds argc, the executable path, NUL padding, then argv.
      # ps escapes some bytes of the argv[0] it prints, so only plain ASCII passes.
      private def self.argv0(pid : Int32) : String?
        mib = StaticArray[LibProc::CTL_KERN, LibProc::KERN_PROCARGS2, pid]
        size = LibC::SizeT.new(0)
        return nil unless LibProc.sysctl(mib.to_unsafe, mib.size.to_u32, nil, pointerof(size), nil, 0) == 0
        buffer = Bytes.new(size)
        return nil unless LibProc.sysctl(mib.to_unsafe, mib.size.to_u32, buffer.to_unsafe, pointerof(size), nil, 0) == 0
        return nil if size <= sizeof(Int32)

        args = buffer[sizeof(Int32), size.to_i - sizeof(Int32)]
        args += args.index(0_u8) || args.size
        args += args.index { |byte| byte != 0_u8 } || args.size
        name = args[0, args.index(0_u8) || args.size]
        return nil if name.empty? || !name.all? { |byte| 0x20 <= byte <= 0x7e }
        String.new(name)
      end

      def self.ps_info(pid : Int64) : ProcessInfo?
        output = IO::Memory.new
        status = Process.run(
          "ps",
          args: ["-o", "ppid=,comm=", "-p", pid.to_s],
          output: output,
          error: Process::Redirect::Close,
        )
        return nil unless status.success?

        ppid_text, _, comm = output.to_s.strip.partition(/\s+/)
        ppid = ppid_text.to_i64?
        return nil unless ppid
        ProcessInfo.new(ppid, comm.strip)
      rescue
        nil
      end
    end
  end
end
