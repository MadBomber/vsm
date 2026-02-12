# frozen_string_literal: true
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "vsm"
require "vsm/ports/chat_tty"
require "securerandom"

class EchoTool < VSM::ToolCapsule
  tool_name "echo"
  tool_description "Echoes a message"
  tool_schema({ type: "object", properties: { text: { type: "string" } }, required: ["text"] })

  def run(args)
    "you said: #{args["text"]}"
  end
end

# Minimal “intelligence” that triggers a tool when user types "echo: ..."
class DemoIntelligence < VSM::Intelligence
  def handle(message, bus:, **)
    case message.kind
    when :user
      if message.payload =~ /\Aecho:\s*(.+)\z/
        bus.emit VSM::Message.new(kind: :tool_call, payload: { tool: "echo", args: { "text" => $1 } }, corr_id: SecureRandom.uuid, meta: message.meta)
      else
        bus.emit VSM::Message.new(kind: :assistant, payload: "Try: echo: hello", meta: message.meta)
      end
      true
    when :tool_result
      # Complete the turn after tool execution
      bus.emit VSM::Message.new(kind: :assistant, payload: "(done)", meta: message.meta)
      true
    else
      false
    end
  end
end

cap = VSM::DSL.define(:demo) do
  identity    klass: VSM::Identity,    args: { identity: "demo", invariants: [] }
  governance  klass: VSM::Governance
  coordination klass: VSM::Coordination
  intelligence klass: DemoIntelligence
  monitoring  klass: VSM::Monitoring
  operations do
    capsule :echo, klass: EchoTool
  end
end

# Use the built-in, customizable ChatTTY port
banner = ->(io) { io.puts "\e[96mEcho demo\e[0m — type 'echo: hello' (Ctrl-C to exit)" }
VSM::Runtime.start(cap, ports: [VSM::Ports::ChatTTY.new(capsule: cap, banner: banner)])
