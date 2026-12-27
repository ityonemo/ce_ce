defmodule CeCe.Messages.Inbound.UserTest do
  use ExUnit.Case

  import CeCe.Test.RoundTrip

  alias CeCe.Payload.User
  alias CeCe.Payload.User.Message
  alias CeCe.Payload.User.ToolResultContent
  alias CeCe.Payload.Common.TextContent

  describe "round-trip" do
    test "user with tool_result" do
      json = ~s|{
        "type": "user",
        "session_id": "abc-123",
        "uuid": "def-456",
        "parent_tool_use_id": null,
        "timestamp": null,
        "message": {
          "role": "user",
          "content": [
            {
              "tool_use_id": "toolu_123",
              "type": "tool_result",
              "content": "file1.txt"
            }
          ]
        }
      }|

      assert_round_trip(json, %User{
        session_id: "abc-123",
        uuid: "def-456",
        parent_tool_use_id: nil,
        timestamp: nil,
        message: %Message{
          content: [
            %ToolResultContent{tool_use_id: "toolu_123", content: "file1.txt"}
          ]
        }
      })
    end

    test "a synthetic user message (the CLI's compaction summary)" do
      json = ~s|{
        "type": "user",
        "isSynthetic": true,
        "session_id": "abc-123",
        "uuid": "def-456",
        "parent_tool_use_id": null,
        "timestamp": "2026-12-27T04:20:26.214Z",
        "message": {
          "role": "user",
          "content": [
            {"type": "text", "text": "This session is being continued..."}
          ]
        }
      }|

      assert_round_trip(json, %User{
        is_synthetic: true,
        session_id: "abc-123",
        uuid: "def-456",
        parent_tool_use_id: nil,
        timestamp: "2026-12-27T04:20:26.214Z",
        message: %Message{
          content: [%TextContent{text: "This session is being continued..."}]
        }
      })
    end
  end

  describe "is_synthetic" do
    test "is nil when the CLI does not send it" do
      json = %{"type" => "user", "message" => %{"role" => "user", "content" => "hi"}}

      refute User.parse(json).is_synthetic
    end

    test "is left off an outbound message" do
      encoded = "hi" |> User.new() |> JSON.encode!() |> JSON.decode!()

      refute Map.has_key?(encoded, "isSynthetic")
      refute Map.has_key?(encoded, "is_synthetic")
    end
  end
end
