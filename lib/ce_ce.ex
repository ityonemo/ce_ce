defmodule CeCe do
  @moduledoc """
  Claude Code Elixir Client.

  A GenServer library wrapping the Claude Code CLI using ProtonStream
  for process management.

  ## Simple Mode

      {:ok, pid} = CeCe.start_link(self(), [])
      CeCe.send_prompt(pid, "Hello, Claude!")

      receive do
        %CeCe.Payload.Assistant{message: message} ->
          IO.inspect(message.content)
      end

  The handler PID receives `CeCe.Payload.t()` structs and `{:cece_stderr, binary}` tuples.

  ## Callback Module Mode

      defmodule MyHandler do
        use GenServer
        @behaviour CeCe

        def start_link(opts), do: CeCe.start_link(__MODULE__, opts, [])

        @impl GenServer
        def init(_), do: {:ok, %{messages: []}}

        @impl CeCe
        def handle_message(message, state) do
          {:noreply, %{state | messages: [message | state.messages]}}
        end
      end

  Implement `@behaviour CeCe` for `handle_message/2`.
  For `handle_stderr/2`, add `@behaviour ProtonStream`.

  ## Options

  - `:cwd` - Working directory for Claude Code (default: `File.cwd!()`)
  - `:name` - GenServer name registration
  - `:continue` - `false` to start a new session rather than continue the
    most recent one in `:cwd` (`--continue`). Default `true`.
  - `:system_prompt` - Optional system prompt passed to Claude CLI
  - `:model` - Optional model override (`--model`); atom or string alias
  - `:disallowed_tools` - Optional list of tool names to deny
    (`--disallowed-tools`)
  - `:settings` - Optional additional settings (`--settings`), as a map;
    encoded to JSON
    (`:opus` / `:sonnet` / `:haiku`) or a full model id. Omit for the account
    default.
  - `:permission_prompt` - `:stdio` to delegate tool-permission decisions to the
    controlling process: the CLI emits a `can_use_tool` control_request over the
    stream on an "ask" outcome (answer it with a control_response), instead of
    resolving permissions itself. Omit to let the CLI decide locally.
  - `:on_json_string` - Optional callback fired with each raw JSON line,
    before it is decoded (see "JSON Callbacks" below)
  - `:on_json_map` - Optional callback fired with the decoded JSON map,
    after `JSON.decode/1` but before `CeCe.Payload.parse/1`

  ## JSON Callbacks

  `:on_json_string` and `:on_json_map` tap the inbound stream as it is processed.
  For every complete newline-delimited line, `:on_json_string` runs first with
  the raw line; if the line decodes to a JSON object, `:on_json_map` then runs
  with the decoded map. Their return values are ignored.

  Each accepts three forms:

  - **1-arity function** — called as `fun.(value)`
  - **2-arity function** — called as `fun.(value, inner_state)`, where
    `inner_state` is the handler state (the PID in simple mode, or the callback
    module's state in callback-module mode)
  - **`{module, function, extra_args}`** — applied as
    `apply(module, function, [value, inner_state | extra_args])`

      CeCe.start_link(self(), on_json_string: fn line, pid -> send(pid, {:raw, line}) end)
  """

  use GenServer
  @behaviour ProtonStream

  require Logger

  alias CeCe.Payload.Assistant
  alias CeCe.Payload.ControlRequest
  alias CeCe.Payload.ControlRequest.ClaudeAuthenticate
  alias CeCe.Payload.ControlRequest.ClaudeOAuthCallback
  alias CeCe.Payload.ControlResponse
  alias CeCe.Payload.User

  # Behaviour callbacks for user modules.

  @callback handle_message(message :: CeCe.Payload.t(), state :: term()) ::
              {:noreply, state :: term()}
              | {:noreply, state :: term(), timeout() | :hibernate | {:continue, term()}}
              | {:stop, reason :: term(), state :: term()}

  @type json :: nil | boolean | number | String.t() | [json] | %{optional(String.t()) => json}

  # ==========================================================================
  # 1. BOILERPLATE & INITIALIZATION
  # ==========================================================================

  defstruct [
    :state,
    :session_id,
    :on_json_map,
    :on_json_string,
    module: __MODULE__,
    buffer: "",
    auth: :unknown
  ]

  @type auth :: :logged_in | :logged_out | :unknown
  @type on_json_string :: {module, atom, [term]} | (String.t(), term -> :ok)
  @type on_json_map :: {module, atom, [term]} | (json, term -> :ok)

  @type state :: %__MODULE__{
          buffer: String.t(),
          state: term(),
          module: module(),
          auth: auth(),
          session_id: String.t() | nil,
          on_json_map: on_json_map | nil,
          on_json_string: on_json_string | nil
        }

  @spec start_link(pid(), keyword()) :: GenServer.on_start()
  @spec start_link(module(), term(), keyword()) :: GenServer.on_start()
  def start_link(module \\ nil, handler, opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    # `:fake` (a test pid) swaps the real claude subprocess for ProtonStream's
    # fake transport. Forward it to ProtonStream, and carry it into the handler
    # so init can skip auth detection (which shells out to `claude`) in fake mode.
    fake = Keyword.take(opts, [:fake])

    # `:env` (a list of `{"KEY", "VALUE"}` binaries) is forwarded to ProtonStream,
    # which sets it on the `claude` port's OS environment.
    proton_opts = Keyword.merge([cd: cwd], Keyword.take(opts, [:name, :fake, :env]))

    ProtonStream.start_link(
      __MODULE__,
      "claude",
      claude_args(opts),
      {module, init_arg(handler, fake)},
      proton_opts
    )
  end

  @doc false
  # The argv for the `claude` subprocess. Public for unit testing (the fake
  # transport only captures the command name, not its args).
  def claude_args(opts) do
    continue(opts) ++
      ~w[--output-format stream-json --input-format stream-json --verbose] ++
      permission_prompt(opts) ++
      system_prompt(opts) ++
      model(opts) ++
      disallowed_tools(opts) ++
      settings(opts)
  end

  # By default the CLI continues the most recent session in the cwd.
  # `continue: false` starts a new one instead; a later start with the
  # default then continues that new session, as it is now the most recent.
  defp continue(opts) do
    if Keyword.get(opts, :continue, true), do: ["--continue"], else: []
  end

  # The callback-module `handler` is a keyword list; carry `:fake` into it so
  # init can skip auth detection. The simple-mode handler is a pid — leave it.
  defp init_arg(handler, fake) when is_list(handler), do: Keyword.merge(handler, fake)
  defp init_arg(handler, _fake), do: handler

  # `permission_prompt: :stdio` makes the CLI delegate tool-permission decisions
  # to the controlling process: on an "ask" outcome it emits a `can_use_tool`
  # control_request over the stream (rather than resolving locally), which the
  # handler answers with a control_response. Without it, the CLI resolves
  # permissions itself and never asks.
  defp permission_prompt(opts) do
    case Keyword.get(opts, :permission_prompt) do
      :stdio -> ["--permission-prompt-tool", "stdio"]
      nil -> []
    end
  end

  defp system_prompt(opts) do
    case Keyword.get(opts, :system_prompt) do
      nil -> []
      prompt -> ["--system-prompt", prompt]
    end
  end

  # `model: :sonnet` (or "sonnet") overrides the model for this session via the
  # CLI's `--model` flag. Accepts atom or string aliases (opus/sonnet/haiku) or a
  # full model id. Without it, the CLI uses the account default.
  defp model(opts) do
    List.wrap(if model = Keyword.get(opts, :model), do: ["--model", to_string(model)])
  end

  # `disallowed_tools: ["SendMessage"]` denies those tools for the session.
  # A list of names rather than a pre-joined string: the caller names the
  # tools, and how the CLI wants them punctuated is this module's business.
  # An empty list passes no flag, so a caller can compute the list freely.
  defp disallowed_tools(opts) do
    case Keyword.get(opts, :disallowed_tools) do
      nil -> []
      [] -> []
      tools -> ["--disallowed-tools", tools |> List.wrap() |> Enum.join(",")]
    end
  end

  # `settings:` loads additional settings for the session, as data.
  #
  # Always encoded, never passed through as a string: the CLI reads a
  # string argument as either a path or as JSON depending on what it
  # looks like, and a caller handing over settings should not have to
  # know which reading it got. A map, so that nested objects -- which is
  # the shape the CLI wants -- encode without special handling.
  defp settings(opts) do
    case Keyword.get(opts, :settings) do
      nil -> []
      settings when is_map(settings) -> ["--settings", JSON.encode!(settings)]
    end
  end

  @impl GenServer
  @spec init({module(), term}) ::
          {:ok, state()}
          | {:ok, state(), timeout() | :hibernate | {:continue, continue_arg :: term()}}
          | :ignore
          | {:stop, reason :: term()}
  @spec init({nil, pid}) :: {:ok, state()}
  def init({module, init_arg}) do
    # In fake mode there is no real `claude` to query; skip auth detection (which
    # shells out) and treat the session as logged in.
    auth = if fake?(init_arg), do: :logged_in, else: detect_auth()
    callbacks = Keyword.take(init_arg, ~w[on_json_map on_json_string]a)

    if module do
      case module.init(init_arg) do
        {:ok, inner_state} ->
          {:ok,
           struct!(__MODULE__, [module: module, state: inner_state, auth: auth] ++ callbacks)}

        {:ok, inner_state, extra} ->
          {:ok,
           struct!(__MODULE__, [module: module, state: inner_state, auth: auth] ++ callbacks),
           extra}

        other ->
          other
      end
    else
      {:ok, struct!(__MODULE__, [state: init_arg, auth: auth] ++ callbacks)}
    end
  end

  defp fake?(init_arg) when is_list(init_arg), do: Keyword.has_key?(init_arg, :fake)
  defp fake?(_init_arg), do: false

  # ==========================================================================
  # 2. API + IMPLEMENTATIONS
  # ==========================================================================

  @spec send_prompt(GenServer.server(), String.t()) :: :ok
  def send_prompt(server, prompt) do
    inject(server, User.new(prompt))
  end

  @typedoc "Something injectable onto the CLI's stdin: a raw line, a control request struct, or a JSON-encodable map."
  @type content :: iodata() | struct() | map()

  @doc """
  Inject `content` onto the wrapped CLI's stdin.

  - **binary / iodata** — written verbatim, as a fast path. The caller is
    responsible for JSONL framing, i.e. for appending the trailing `"\\n"`.
  - **struct with a `:session_id` field** (a `ControlRequest` envelope, a
    `User` message, ...) — stamped with the current `session_id` then
    JSON-encoded + newline framed. If the calling process has cached the
    session_id (see `save_session_id/1`) this is done inline; otherwise it is
    routed through the GenServer, which holds the latest session_id.
  - **any other map / struct** — JSON-encoded and newline framed.
  """
  @spec inject(GenServer.server(), content()) :: :ok
  def inject(server, content) when is_binary(content) or is_list(content) do
    ProtonStream.command(server, content)
  end

  def inject(server, %_{} = content) do
    if stamped = with_session_id(content) do
      ProtonStream.command(server, [JSON.encode_to_iodata!(stamped), "\n"])
    else
      GenServer.call(server, {:inject, content})
    end
  end

  def inject(server, content) do
    ProtonStream.command(server, [JSON.encode_to_iodata!(content), "\n"])
  end

  defp inject_impl(content, _from, state) do
    content
    |> Map.replace(:session_id, state.session_id)
    |> JSON.encode_to_iodata!()
    |> then(&ProtonStream.command(self(), [&1, "\n"]))

    {:reply, :ok, state}
  end

  @doc """
  Whether the wrapped `claude` CLI was authenticated at startup.

  Reflects the auth state detected in `init/1`; returns `:unknown` if the check
  could not run.
  """
  @spec logged_in?(GenServer.server()) :: boolean()
  def logged_in?(server), do: GenServer.call(server, :cece_logged_in?)

  defp logged_in_impl(_from, state) do
    {:reply, state.auth == :logged_in, state}
  end

  @doc """
  Begin an interactive Claude login over the live session.

  Injects a `claude_authenticate` control request. Fire-and-forget: the CLI's
  `control_response` (carrying `manualUrl`) arrives via the normal message path
  (`handle_message`). Open `manualUrl`, authorize, and pass the resulting
  `code#state` string to `auth_response/2`.
  """
  @spec request_auth(GenServer.server()) :: :ok
  def request_auth(server), do: control_request(server, %ClaudeAuthenticate{})

  @doc """
  Complete an interactive Claude login.

  `pasted` is the `code#state` string shown after authorizing `manualUrl`
  (the part before `#` is the authorization code, after is the state). Injects a
  `claude_oauth_callback` control request; the success `control_response` (with
  account info) arrives via the normal message path.
  """
  @spec auth_response(GenServer.server(), String.t()) :: :ok
  def auth_response(server, pasted) when is_binary(pasted) do
    {code, state} = _split_auth_code(pasted)
    control_request(server, %ClaudeOAuthCallback{authorizationCode: code, state: state})
  end

  @doc """
  Clear the stored Claude credential by running `claude auth logout` against the
  `CLAUDE_CONFIG_DIR`.

  This is an out-of-band subprocess (it does not touch the live session); the
  caller is responsible for stopping any running session first, since a live
  session holds its auth token in memory. The `server` argument is accepted for
  API symmetry with the other auth functions but is unused.
  """
  @spec logout(GenServer.server()) :: :ok | {:error, String.t()}
  def logout(_server \\ nil) do
    case System.cmd("claude", ["auth", "logout"], stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Cache the current session id in the calling process's dictionary.

  A process that sends many messages can call this on every inbound message to
  cache the session id locally, letting `inject/2` stamp outbound structs inline
  (skipping a round-trip through the GenServer). Pipe-friendly: returns its
  argument unchanged. A process using this fast path MUST call it on every
  message receipt to keep the cached id current.
  """
  @spec save_session_id(msg) :: msg when msg: var
  def save_session_id(%_{session_id: session_id} = struct) do
    Process.put(:cece_session_id, session_id)
    struct
  end

  def save_session_id(fallback), do: fallback

  # Simple mode callback: deliver the message to the handler PID.
  def handle_message(message, handler) when is_pid(handler) do
    send(handler, message)
    {:noreply, handler}
  end

  # ==========================================================================
  # 3. PROTONSTREAM CALLBACKS
  # ==========================================================================

  @impl ProtonStream
  def handle_stdout(data, state) do
    {new_buffer, new_state} = process_buffer(state.buffer <> data, state)
    {:noreply, %{new_state | buffer: new_buffer}}
  end

  @impl ProtonStream
  def handle_stderr(data, state) when state.module == __MODULE__ do
    send(state.state, {:cece_stderr, data})
    {:noreply, state}
  end

  def handle_stderr(data, %{module: module} = state) do
    if function_exported?(module, :handle_stderr, 2) do
      case module.handle_stderr(data, state.state) do
        {:noreply, new_inner_state} ->
          {:noreply, %{state | state: new_inner_state}}

        {:noreply, new_inner_state, extra} ->
          {:noreply, %{state | state: new_inner_state}, extra}

        {:stop, reason, new_inner_state} ->
          {:stop, reason, %{state | state: new_inner_state}}
      end
    else
      {:noreply, state}
    end
  end

  @impl ProtonStream
  def handle_exit(reason, state) do
    {:stop, reason, state}
  end

  # ==========================================================================
  # 4. HELPER FUNCTIONS
  # ==========================================================================

  # Detect whether the `claude` CLI is authenticated by running its own
  # out-of-band status command. The stream-json `system/init` message cannot
  # distinguish logged-in from logged-out (it reports apiKeySource "none" in
  # both), so this subprocess is the only reliable signal. It reads the same
  # CLAUDE_CONFIG_DIR the session uses (inherited from the BEAM env).
  defp detect_auth do
    case System.cmd("claude", ["auth", "status", "--json"], stderr_to_stdout: true) do
      {output, 0} -> parse_auth_status(output)
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  @doc false
  # Maps the JSON from `claude auth status --json` to an auth atom. Public for
  # testing as a pure function.
  def parse_auth_status(json) do
    case JSON.decode(json) do
      {:ok, %{"loggedIn" => true}} -> :logged_in
      {:ok, %{"loggedIn" => false}} -> :logged_out
      _ -> :unknown
    end
  end

  @doc false
  # Splits the pasted `code#state` string into `{code, state}`. Public for
  # testing.
  def _split_auth_code(pasted) do
    case String.split(pasted, "#", parts: 2) do
      [code, state] -> {code, state}
      [code] -> {code, ""}
    end
  end

  # Wrap a control-request subtype in a ControlRequest envelope (with a fresh
  # request_id) and inject it. inject/2 stamps the envelope's session_id.
  defp control_request(server, request_struct) do
    inject(server, ControlRequest.new(request_struct))
  end

  # Stamp a struct with the calling process's cached session id, or nil if none
  # is cached (in which case inject/2 falls back to the GenServer).
  defp with_session_id(struct) when is_map_key(struct, :session_id) do
    if session_id = Process.get(:cece_session_id) do
      %{struct | session_id: session_id}
    end
  end

  defp with_session_id(_struct), do: nil

  @spec run_callback(state, :on_json_string, String.t()) :: :ok
  @spec run_callback(state, :on_json_map, json) :: :ok
  defp run_callback(state, callback, value) do
    case Map.fetch!(state, callback) do
      nil ->
        :ok

      {mod, fun, extra_args} ->
        apply(mod, fun, [value, state.state | extra_args])

      fun when is_function(fun, 2) ->
        fun.(value, state.state)

      fun when is_function(fun, 1) ->
        fun.(value)
    end
  end

  defp process_buffer(buffer, state) do
    case String.split(buffer, "\n", parts: 2) do
      [complete_json, rest] ->
        run_callback(state, :on_json_string, complete_json)

        new_state =
          case parse_json(complete_json, state) do
            {:ok, message} ->
              deliver_message(message, state)

            {:error, _reason} ->
              state
          end

        process_buffer(rest, new_state)

      [incomplete] ->
        {incomplete, state}
    end
  end

  defp parse_json("", _), do: {:error, :empty}

  defp parse_json(json_string, state) do
    case JSON.decode(json_string) do
      {:ok, map} when is_map(map) ->
        run_callback(state, :on_json_map, map)
        # Emit telemetry with the raw decoded map BEFORE parsing, so every
        # inbound message is observable even if CeCe.Payload.parse/1 raises
        # (e.g. an unknown type or a key the schema renamed).
        :telemetry.execute(
          [:ce_ce, :message, :received],
          %{system_time: System.system_time()},
          %{raw: map, json: json_string}
        )

        {:ok, CeCe.Payload.parse(map)}

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  defp deliver_message(message, state) do
    state =
      message
      |> capture_session_id(state)
      |> then(&track_auth(message, &1))

    case state.module.handle_message(message, state.state) do
      {:noreply, new_inner_state} ->
        %{state | state: new_inner_state}

      {:noreply, new_inner_state, _extra} ->
        %{state | state: new_inner_state}

      {:stop, reason, new_inner_state} ->
        throw({:stop, reason, %{state | state: new_inner_state}})
    end
  end

  # Remember the most recent session_id seen on an inbound message, so outbound
  # control requests / messages can be stamped with it (see inject/2).
  defp capture_session_id(message, state) do
    if session_id = Map.get(message, :session_id) do
      %{state | session_id: session_id}
    else
      state
    end
  end

  @doc false
  # Keep state.auth current from auth transitions observed in the message stream,
  # so logged_in? stays accurate without re-running `claude auth status`:
  #   - a login-success control_response (carries an "account" key) => :logged_in
  #   - an assistant "authentication_failed" error                  => :logged_out
  # (Logout flips auth back implicitly: Pepper restarts the agent, so init's
  # detect_auth re-runs logged-out.) Public for testing.
  def track_auth(%ControlResponse{response: %{response: %{"account" => _}}}, state) do
    %{state | auth: :logged_in}
  end

  def track_auth(%Assistant{error: "authentication_failed"}, state) do
    %{state | auth: :logged_out}
  end

  def track_auth(_message, state), do: state

  # ==========================================================================
  # 5. ROUTER
  # ==========================================================================

  # CeCe-owned calls are matched first, so they work in both simple and callback
  # mode; anything else is forwarded to the user module.

  @impl GenServer
  def handle_call(:cece_logged_in?, from, state), do: logged_in_impl(from, state)

  def handle_call({:inject, content}, from, state), do: inject_impl(content, from, state)

  def handle_call(msg, from, state) when state.module != __MODULE__ do
    if function_exported?(state.module, :handle_call, 3) do
      case state.module.handle_call(msg, from, state.state) do
        {:reply, reply, new_inner_state} ->
          {:reply, reply, %{state | state: new_inner_state}}

        {:reply, reply, new_inner_state, extra} ->
          {:reply, reply, %{state | state: new_inner_state}, extra}

        {:noreply, new_inner_state} ->
          {:noreply, %{state | state: new_inner_state}}

        {:noreply, new_inner_state, extra} ->
          {:noreply, %{state | state: new_inner_state}, extra}

        {:stop, reason, reply, new_inner_state} ->
          {:stop, reason, reply, %{state | state: new_inner_state}}

        {:stop, reason, new_inner_state} ->
          {:stop, reason, %{state | state: new_inner_state}}
      end
    else
      {:reply, {:error, :not_implemented}, state}
    end
  end

  @impl GenServer
  def handle_cast(msg, state) when state.module != __MODULE__ do
    if function_exported?(state.module, :handle_cast, 2) do
      case state.module.handle_cast(msg, state.state) do
        {:noreply, new_inner_state} ->
          {:noreply, %{state | state: new_inner_state}}

        {:noreply, new_inner_state, extra} ->
          {:noreply, %{state | state: new_inner_state}, extra}

        {:stop, reason, new_inner_state} ->
          {:stop, reason, %{state | state: new_inner_state}}
      end
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  # Transport-level port exits are ours to handle, not the callback module's:
  # forwarding `{:EXIT, port, _}` to a `use GenServer` handler makes it log an
  # "unexpected message" warning. The port closing means the wrapped `claude`
  # process ended — surface that as a warning here instead.
  def handle_info({:EXIT, port, _reason}, state) when is_port(port) do
    Logger.warning("claude code process has lost connection")
    {:noreply, state}
  end

  def handle_info(msg, state) do
    if state.module != __MODULE__ and function_exported?(state.module, :handle_info, 2) do
      case state.module.handle_info(msg, state.state) do
        {:noreply, new_inner_state} ->
          {:noreply, %{state | state: new_inner_state}}

        {:noreply, new_inner_state, extra} ->
          {:noreply, %{state | state: new_inner_state}, extra}

        {:stop, reason, new_inner_state} ->
          {:stop, reason, %{state | state: new_inner_state}}
      end
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_continue(continue_arg, state) when state.module != __MODULE__ do
    if function_exported?(state.module, :handle_continue, 2) do
      case state.module.handle_continue(continue_arg, state.state) do
        {:noreply, new_inner_state} ->
          {:noreply, %{state | state: new_inner_state}}

        {:noreply, new_inner_state, extra} ->
          {:noreply, %{state | state: new_inner_state}, extra}

        {:stop, reason, new_inner_state} ->
          {:stop, reason, %{state | state: new_inner_state}}
      end
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(reason, state) when state.module != __MODULE__ do
    if function_exported?(state.module, :terminate, 2) do
      state.module.terminate(reason, state.state)
    else
      :ok
    end
  end

  def terminate(_reason, _state), do: :ok
end
