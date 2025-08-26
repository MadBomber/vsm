# frozen_string_literal: true
require "async"
require "ruby_llm"
require "json"

module VSM
  module Drivers
    module RubyLLM
      class AsyncDriver
        def initialize(provider:, model:, **options)
          @provider = provider
          @model = model
          @options = options
        end

        def run!(conversation:, tools:, policy: {}, &emit)
          Async do
            begin
              # Convert VSM conversation format to RubyLLM format
              messages = to_ruby_llm_messages(conversation, policy[:system_prompt])
              tool_schemas = normalize_ruby_llm_tools(tools)

              # Debug logging
              if ENV["VSM_DEBUG_STREAM"] == "1"
                $stderr.puts "RubyLLM => messages: #{messages.length} messages"
                $stderr.puts "RubyLLM => tools count: #{tool_schemas.length}"
                $stderr.puts "RubyLLM => system_prompt: #{policy[:system_prompt]&.slice(0, 100)}..."
              end

              # Build the prompt for RubyLLM
              full_prompt = build_prompt(messages, tool_schemas, policy[:system_prompt])

              # Configure RubyLLM properly
              ::RubyLLM.configure do |config|
                case @provider
                when :openai
                  config.openai_api_key = ENV['OPENAI_API_KEY']
                when :anthropic
                  config.anthropic_api_key = ENV['ANTHROPIC_API_KEY']
                when :ollama
                  config.ollama_api_base = ENV['OLLAMA_API_BASE'] || 'http://localhost:11434'
                end
              end

              # Create RubyLLM client - corrected for new API
              client = ::RubyLLM.chat(provider: @provider, model: @model) do
                # The block content doesn't matter for tool-based usage
                "System initialized"
              end

              # Make the request using corrected API
              if tool_schemas.any?
                # Use tool calling if tools are available
                # For now, use simple chat and parse the response for tool calls
                response_message = client.ask(full_prompt)
                response = response_message.content
                parse_response_for_tools(response, tool_schemas, emit)
              else
                # Simple text generation
                response_message = client.ask(full_prompt)
                response = response_message.content
                emit.call(:assistant_final, response)
              end

            rescue => e
              $stderr.puts "RubyLLM Error: #{e.class}: #{e.message}" if ENV["VSM_DEBUG_STREAM"] == "1"
              emit.call(:assistant_final, "I apologize, but I encountered an error while processing your request.")
            end
          end
          :done
        end

        private

        def to_ruby_llm_messages(conversation, system_prompt)
          messages = []
          
          # Add system message if provided
          if system_prompt && !system_prompt.empty?
            messages << { role: "system", content: system_prompt }
          end

          # Convert conversation history
          conversation.each do |msg|
            case msg[:role]
            when "user"
              messages << { role: "user", content: msg[:content].to_s }
            when "assistant"
              messages << { role: "assistant", content: msg[:content].to_s }
            when "assistant_tool_calls"
              # For RubyLLM, we'll represent tool calls in the assistant message
              tool_calls_text = Array(msg[:tool_calls]).map do |tc|
                "CALLING TOOL: #{tc[:name]}(#{JSON.generate(tc[:arguments] || {})})"
              end.join("\n")
              messages << { role: "assistant", content: tool_calls_text }
            when "tool_result"
              # Represent tool results as user messages
              messages << { 
                role: "user", 
                content: "TOOL RESULT from #{msg[:name]}: #{msg[:content]}" 
              }
            end
          end

          messages
        end

        def normalize_ruby_llm_tools(tools)
          Array(tools).map { |tool| normalize_ruby_llm_tool(tool) }
        end

        def normalize_ruby_llm_tool(tool)
          if tool.respond_to?(:name) && tool.respond_to?(:description)
            # VSM Tool Descriptor
            {
              name: tool.name,
              description: tool.description,
              schema: tool.schema
            }
          elsif tool.is_a?(Hash)
            # Hash format
            {
              name: tool[:name] || tool["name"],
              description: tool[:description] || tool["description"],
              schema: tool[:schema] || tool["schema"] || {}
            }
          else
            raise TypeError, "unsupported tool descriptor: #{tool.inspect}"
          end
        end

        def build_prompt(messages, tool_schemas, system_prompt)
          prompt_parts = []

          # Add system prompt
          if system_prompt && !system_prompt.empty?
            prompt_parts << "SYSTEM: #{system_prompt}"
          end

          # Add available tools
          if tool_schemas.any?
            prompt_parts << "\nAVAILABLE TOOLS:"
            tool_schemas.each do |tool|
              prompt_parts << "- #{tool[:name]}: #{tool[:description]}"
              if tool[:schema] && !tool[:schema].empty?
                prompt_parts << "  Schema: #{JSON.generate(tool[:schema])}"
              end
            end
            prompt_parts << "\nTo call a tool, respond with JSON in this format:"
            prompt_parts << '{"action": "call_tool", "tool": "tool_name", "arguments": {...}}'
            prompt_parts << "To provide a regular response, respond with:"
            prompt_parts << '{"action": "respond", "content": "your response"}'
          end

          # Add conversation history
          prompt_parts << "\nCONVERSATION:"
          messages.each do |msg|
            case msg[:role]
            when "system"
              # Already handled above
            when "user"
              prompt_parts << "USER: #{msg[:content]}"
            when "assistant"  
              prompt_parts << "ASSISTANT: #{msg[:content]}"
            end
          end

          prompt_parts << "\nASSISTANT:"
          prompt_parts.join("\n")
        end

        def build_tool_calling_schema(tool_schemas)
          {
            type: "object",
            properties: {
              action: {
                type: "string",
                enum: ["call_tool", "respond"],
                description: "Whether to call a tool or provide a direct response"
              },
              tool: {
                type: "string", 
                enum: tool_schemas.map { |t| t[:name] },
                description: "Name of the tool to call (only if action is call_tool)"
              },
              arguments: {
                type: "object",
                description: "Arguments for the tool call (only if action is call_tool)"
              },
              content: {
                type: "string",
                description: "Response content (only if action is respond)"
              }
            },
            required: ["action"],
            additionalProperties: false
          }
        end

        def parse_response_for_tools(response, tool_schemas, emit)
          # Simple parsing - look for JSON-like tool calls in the response
          if response.include?('"action":') && response.include?('"call_tool"')
            begin
              # Try to parse the entire response as JSON first
              parsed = JSON.parse(response.strip)
              parse_structured_result(parsed, emit)
              return
            rescue JSON::ParserError => e
              # Fallback: Try to extract JSON with better regex that handles nested objects
              # This regex counts braces to handle nested JSON
              brace_count = 0
              start_pos = response.index('{')
              if start_pos
                end_pos = start_pos
                response[start_pos..-1].each_char.with_index(start_pos) do |char, i|
                  case char
                  when '{'
                    brace_count += 1
                  when '}'
                    brace_count -= 1
                    if brace_count == 0
                      end_pos = i
                      break
                    end
                  end
                end
                
                if brace_count == 0
                  json_string = response[start_pos..end_pos]
                  parsed = JSON.parse(json_string)
                  parse_structured_result(parsed, emit)
                  return
                end
              end
            end
          end
          
          # No tool call detected, return as regular response
          emit.call(:assistant_final, response)
        end

        def parse_structured_result(result, emit)
          if ENV["VSM_DEBUG_STREAM"] == "1"
            $stderr.puts "RubyLLM <= structured result: #{result.inspect}"
          end

          case result
          when Hash
            action = result["action"] || result[:action]
            
            case action
            when "call_tool"
              tool_name = result["tool"] || result[:tool]
              arguments = result["arguments"] || result[:arguments] || {}
              
              if tool_name
                tool_calls = [{
                  id: "call_#{SecureRandom.hex(4)}",
                  name: tool_name,
                  arguments: arguments
                }]
                emit.call(:tool_calls, tool_calls)
              else
                emit.call(:assistant_final, "I need to call a tool but the tool name is missing.")
              end
              
            when "respond"
              content = result["content"] || result[:content] || ""
              emit.call(:assistant_final, content)
              
            else
              # Fallback for unexpected format
              emit.call(:assistant_final, result.to_s)
            end
            
          when String
            # Try to parse as JSON first
            begin
              parsed = JSON.parse(result)
              parse_structured_result(parsed, emit)
            rescue JSON::ParserError
              # Treat as regular response
              emit.call(:assistant_final, result)
            end
            
          else
            # Fallback
            emit.call(:assistant_final, result.to_s)
          end
        end
      end
    end
  end
end