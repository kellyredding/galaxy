require "json"

module GalaxyLedger
  module Hooks
    # Reads a Claude Code transcript JSONL file, mostly for what became of the
    # messages it queued: those sent while a turn was running.
    module TranscriptScanner
      struct FollowUpMessage
        getter content : String
        getter timestamp : String

        def initialize(
          @content : String,
          @timestamp : String,
        )
        end

        def to_json(json : JSON::Builder)
          json.object do
            json.field "content", @content
            json.field "timestamp", @timestamp
          end
        end
      end

      # The queued messages the turn now ending took, each once: those delivered
      # or folded in since the turn before it ended, but for the `prompt` that
      # started it and task notifications. Empty if the file can't be read.
      # For one that failed, `failed_since` is when it began, and only those
      # taken before its API error count: more may follow that by the time it
      # is read.
      def self.follow_up_messages(
        transcript_path : String,
        claude_session_id : String,
        prompt : String? = nil,
        failed_since : String? = nil,
      ) : Array(FollowUpMessage)
        return [] of FollowUpMessage unless File.exists?(
                                              transcript_path,
                                            )

        turn = TurnRecords.new(claude_session_id, time_of(failed_since))
        number = 0

        File.each_line(transcript_path) do |line|
          number += 1
          next if line.empty?

          begin
            turn.read(JSON.parse(line), number)
          rescue
            next # Skip malformed JSONL lines
          end
        end

        turn.follow_ups(prompt)
      rescue
        [] of FollowUpMessage
      end

      def self.time_of(stamp : String?) : Time?
        stamp.try { |text| Time.parse_rfc3339(text) }
      rescue
        nil
      end

      # How far a queued record's stamp may be from the one its delivery names.
      SAME_INSTANT_MS = 10

      # The record Claude Code writes on taking a queued message: a `user`
      # record, or an attachment for one folded into a running turn.
      private record Delivery, queued_ms : Int64, at : Time, text : String?

      def self.delivery(json : JSON::Any) : Delivery?
        stamp = json["timestamp"]?.try(&.as_s?)
        return nil unless stamp

        case json["type"]?.try(&.as_s?)
        when "user"
          queued_ms = json["sentAtMs"]?.try(&.as_i64?)
          return nil unless queued_ms
          content = json["message"]?.try(&.["content"]?)
        when "attachment"
          attached = json["attachment"]?
          return nil unless attached
          return nil unless attached["type"]?.try(&.as_s?) == "queued_command"
          queued = attached["timestamp"]?.try(&.as_s?) || stamp
          queued_ms = Time.parse_rfc3339(queued).to_unix_ms
          content = attached["prompt"]?
        else
          return nil
        end

        Delivery.new(queued_ms, Time.parse_rfc3339(stamp), text_of(content))
      end

      # A prompt's words; nil for a tool's result.
      def self.text_of(content : JSON::Any?) : String?
        return nil unless content
        if text = content.as_s?
          return text
        end

        blocks = content.as_a?
        return nil unless blocks
        return nil if blocks.any? { |b| b["type"]?.try(&.as_s?) == "tool_result" }
        texts = blocks.compact_map { |b| b["text"]?.try(&.as_s?) }
        texts.empty? ? nil : texts.join("\n")
      end

      # One enqueue, and the line that shows it was taken, if any does.
      private class Queued
        getter line : Int32
        getter timestamp : String
        getter ms : Int64
        getter content : String?
        property taken_line : Int32?
        property delivered_text : String?

        def initialize(@line, @timestamp, @content)
          @ms = Time.parse_rfc3339(@timestamp).to_unix_ms
        end
      end

      # What a transcript holds about the turn now ending. It began after the
      # last record that ends a turn, which a turn nobody sent has no other mark of.
      private class TurnRecords
        @queued = [] of Queued
        @deliveries = [] of {Int32, Delivery}
        @typed = [] of {Int32, String}
        @replies = [] of Int32
        @began_after = 0
        @failed_at : Int32?
        # The lines the failing turn ran between, once its API error is read.
        @failed_turn : {Int32, Int32}?

        def initialize(@claude_session_id : String, @failed_since : Time? = nil)
        end

        def read(json : JSON::Any, line : Int32)
          case json["type"]?.try(&.as_s?)
          when "queue-operation" then read_operation(json, line)
          when "system"
            subtype = json["subtype"]?.try(&.as_s?)
            end_turn(line) if subtype.in?("turn_duration", "stop_hook_summary")
          when "assistant"
            follow_failure
            if json["isApiErrorMessage"]?.try(&.as_bool?)
              read_failure(json, line)
            else
              @replies << line
            end
          when "user"
            follow_failure
            read_prompt(json, line)
          when "attachment"
            if delivery = TranscriptScanner.delivery(json)
              follow_failure
              @deliveries << {line, delivery}
            end
          end
        end

        def follow_ups(prompt : String?) : Array(FollowUpMessage)
          match_deliveries

          after, upto = @failed_turn || {@began_after, Int32::MAX}
          taken = @queued.select do |q|
            (line = q.taken_line) ? after < line <= upto : false
          end
          opener = prompt.try { |text| opening(text, taken, after, upto) }

          taken.compact_map do |queued|
            next if queued == opener
            content = queued.content || queued.delivered_text
            next if content.nil? || content.empty?
            next if content.starts_with?("<task-notification>")
            FollowUpMessage.new(content: content, timestamp: queued.timestamp)
          end
        end

        private def read_operation(json : JSON::Any, line : Int32)
          return unless json["sessionId"]?.try(&.as_s?) == @claude_session_id
          content = json["content"]?.try(&.as_s?)

          return unless json["operation"]?.try(&.as_s?) == "enqueue"

          if stamp = json["timestamp"]?.try(&.as_s?)
            @queued << Queued.new(line, stamp, content)
          end
        end

        private def read_prompt(json : JSON::Any, line : Int32)
          content = json["message"]?.try(&.["content"]?)
          text = TranscriptScanner.text_of(content)

          if text && text.starts_with?("[Request interrupted by user")
            end_turn(line)
          elsif delivery = TranscriptScanner.delivery(json)
            @deliveries << {line, delivery}
          elsif text && !json["isMeta"]?.try(&.as_bool?)
            @typed << {line, text}
          end
        end

        private def end_turn(line : Int32)
          @began_after = line
          @failed_at = nil
        end

        # An error stamped before the failing turn began ended an earlier one,
        # and only one stamped since can be the failing turn's own.
        private def read_failure(json : JSON::Any, line : Int32)
          since = @failed_since
          at = TranscriptScanner.time_of(json["timestamp"]?.try(&.as_s?))

          if since && at && at < since
            end_turn(line)
          else
            @failed_at = line
            @failed_turn = {@began_after, line} if since && at
          end
        end

        # An API error ends its turn, but may be the last thing in the one
        # now ending, so it counts only once something follows it.
        private def follow_failure
          if failed_at = @failed_at
            end_turn(failed_at)
          end
        end

        # A delivery names its enqueue by the time queued, but the enqueue may
        # be stamped well after that, so an earlier one with its words will do.
        private def match_deliveries
          @deliveries.each do |(line, delivery)|
            words = delivery.text.try(&.strip)
            queued = @queued
              .select do |q|
                next false if q.taken_line
                next true if (q.ms - delivery.queued_ms).abs <= SAME_INSTANT_MS
                !words.nil? && q.line < line && q.content.try(&.strip) == words
              end
              .min_by? { |q| (q.ms - delivery.queued_ms).abs }
            next unless queued
            queued.taken_line = line
            queued.delivered_text = delivery.text
          end
        end

        # The queued message that is the turn's own prompt: the first matching
        # one delivered before any reply, unless the prompt was typed.
        private def opening(prompt : String, taken : Array(Queued), after : Int32, upto : Int32) : Queued?
          replied = {@replies.find { |l| l > after } || upto, upto}.min
          wanted = prompt.strip

          typed = @typed.find do |(line, text)|
            line > after && line < replied && text.strip == wanted
          end
          return nil if typed

          taken
            .select { |q| q.taken_line.not_nil! < replied }
            .sort_by(&.taken_line.not_nil!)
            .find { |q| q.content.try(&.strip) == wanted || q.delivered_text.try(&.strip) == wanted }
        end
      end

      # What became of a message Claude Code queued.
      #
      # `Gone` is a fact from the transcript, `Unknown` the absence of
      # one, and they are worth separating: a caller may discard a
      # prompt it knows will never be a turn, but discarding one it
      # merely cannot vouch for throws away the only copy of what the
      # user asked.
      enum QueueState
        Queued
        Gone
        Unknown
      end

      # Where a queued prompt stood at the instant a turn ended.
      #
      #   enqueue  set aside
      #   dequeue  delivered to the model; names no content
      #   remove   folded into the running turn (`absorbed_mid_turn`)
      #   popAll   the whole queue discarded
      #
      # Only the prompt's latest enqueue and what follows it are read:
      # replaying the whole file drifts, since some items leave the
      # queue with no record naming them. After that enqueue, a dequeue,
      # popAll, or remove naming the prompt before `ended_at` means the
      # ended turn took it — Gone. A dequeue after `ended_at` is the
      # prompt starting its own turn, so it does not count.
      #
      # Exact to the millisecond: twelve of fifteen measured dequeues
      # landed within the second their turn ended.
      #
      # An enqueue can carry no text. A delivery of the prompt naming one, also
      # before `ended_at`, is Gone too: it has left the queue.
      def self.queue_state(
        transcript_path : String?,
        prompt : String,
        ended_at : Time = Time.utc,
      ) : QueueState
        return QueueState::Unknown unless transcript_path
        return QueueState::Unknown unless File.exists?(transcript_path)

        ops = [] of Tuple(Time, String, String?)
        deliveries = [] of Delivery

        File.each_line(transcript_path) do |line|
          next unless line.includes?("queue-operation") ||
                      line.includes?(%("sentAtMs")) ||
                      line.includes?("queued_command")

          begin
            json = JSON.parse(line)
            if delivered = delivery(json)
              deliveries << delivered if delivered.at < ended_at
              next
            end
          rescue
            next
          end

          next unless json["type"]?.try(&.as_s?) == "queue-operation"
          stamp = json["timestamp"]?.try(&.as_s?)
          operation = json["operation"]?.try(&.as_s?)
          next unless stamp && operation

          begin
            at = Time.parse_rfc3339(stamp)
          rescue
            next
          end
          next unless at < ended_at

          ops << {at, operation, json["content"]?.try(&.as_s?)}
        end

        enqueued_at = ops
          .select { |(_, op, content)| op == "enqueue" && content == prompt }
          .max_of? { |(at, _, _)| at }

        names = ->(found : Delivery, at : Time) do
          (found.queued_ms - at.to_unix_ms).abs <= SAME_INSTANT_MS
        end
        wanted = deliveries.select { |d| d.text.try(&.strip) == prompt.strip }
        delivered_at = ops
          .select { |(at, op, _)| op == "enqueue" && wanted.any? { |d| names.call(d, at) } }
          .max_of? { |(at, _, _)| at }

        if delivered_at && (enqueued_at.nil? || delivered_at >= enqueued_at)
          # A later one with no text, not yet taken, may be the same words again.
          waiting = ops.any? do |(at, op, content)|
            op == "enqueue" && content.nil? && at > delivered_at &&
              deliveries.none? { |d| names.call(d, at) }
          end
          return waiting ? QueueState::Unknown : QueueState::Gone
        end

        return QueueState::Unknown unless enqueued_at

        taken = ops.any? do |(at, op, content)|
          at >= enqueued_at &&
            (op == "dequeue" || op == "popAll" ||
              (op == "remove" && content == prompt))
        end

        taken ? QueueState::Gone : QueueState::Queued
      rescue
        QueueState::Unknown
      end

      # The launch identifier of the process a fork was taken from.
      #
      # A fork's transcript opens with records copied from its parent, which
      # keep the parent's `session_id` — the identifier its process was
      # launched with, stable across /clear. The fork's own records carry its
      # new id, so the first that differs names the parent.
      def self.forked_from(
        transcript_path : String,
        own_session_id : String,
      ) : String?
        return nil unless File.exists?(transcript_path)

        File.each_line(transcript_path) do |line|
          next unless line.includes?(%("session_id"))

          sid = begin
            JSON.parse(line)["session_id"]?.try(&.as_s?)
          rescue
            nil
          end
          return sid if sid && !sid.empty? && sid != own_session_id
        end

        nil
      rescue
        nil
      end

      TAIL_BYTES = 65_536

      # The session a transcript's conversation was handed to, if any.
      #
      # Mirrors Claude Code's own reader: walking back from the end, a
      # `continued-in` record counts only if no user or assistant record
      # follows it — one after it means the conversation came back.
      def self.continued_in(transcript_path : String) : String?
        return nil unless File.exists?(transcript_path)

        tail = File.open(transcript_path) do |file|
          file.seek({file.size - TAIL_BYTES, 0}.max)
          file.gets_to_end
        end

        tail.lines.reverse_each do |line|
          next unless line.includes?(%("type":"continued-in")) ||
                      line.includes?(%("type":"user")) ||
                      line.includes?(%("type":"assistant"))

          json = begin
            JSON.parse(line)
          rescue
            next
          end

          case json["type"]?.try(&.as_s?)
          when "continued-in"
            return json["continuedInSessionId"]?.try(&.as_s?)
          when "user", "assistant"
            return nil
          end
        end

        nil
      rescue
        nil
      end
    end
  end
end
