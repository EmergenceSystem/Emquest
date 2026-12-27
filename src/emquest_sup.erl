%%%-------------------------------------------------------------------
%%% @doc Emquest top-level supervisor.
%%%
%%% Starts the Cowboy HTTP listener when HTTP mode is enabled and
%%% registers the URL routing table. Runs with a `one_for_one'
%%% strategy — the supervisor itself has no child workers beyond
%%% the Cowboy listener, which is managed by Ranch internally.
%%%
%%% === Routing table ===
%%%
%%% ```
%%% GET  /                → emquest_handler (serves index.html)
%%% POST /query           → emquest_handler (SSE pipeline)
%%% GET  /drift           → emquest_handler (serves drift.html)
%%% GET  /preview         → emquest_handler (URL description proxy)
%%% GET  /network         → emquest_handler (serves network.html)
%%% GET  /network/peers   → emquest_handler (JSON peer list)
%%% GET  /admin            → emquest_handler (admin shell page)
%%% GET  /admin/me          → emquest_handler (gated: authenticated admin's name)
%%% GET  /admin/peers      → emquest_handler (gated JSON peer list)
%%% POST /admin/ban        → emquest_handler (gated: ban a peer)
%%% POST /admin/unban      → emquest_handler (gated: unban a peer)
%%% POST /admin/trust      → emquest_handler (gated: set peer trust)
%%% GET  /favicon.ico     → cowboy_static   (priv/static/favicon.ico)
%%% GET  /static/[...]    → cowboy_static   (priv/static/)
%%% '''
%%%
%%% === Modes ===
%%%
%%% Full mode (HTTP + CLI):
%%% ```
%%% rebar3 shell
%%% '''
%%%
%%% CLI only (no HTTP server):
%%% ```
%%% EMQUEST_HTTP=false rebar3 shell
%%% '''
%%%
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_sup).
-behaviour(supervisor).

-export([start_link/0, init/1, mime/1]).

%% @doc Start the top-level supervisor.
%% @end
-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% @doc Initialise the supervisor.
%%
%% In HTTP mode, compiles the Cowboy routing table and starts the
%% TCP listener on the configured port (default: 8079).
%% In CLI-only mode, returns an empty child list.
%% @end
-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    emquest_ratelimit:init(),
    _ = timer:apply_interval(3600000, emquest_ratelimit, sweep, [3600]),
    %% Open the moderation-reports DETS table at boot (rather than lazily on
    %% first report) so the file is ready and errors surface early.
    _ = (catch emquest_reports:open()),
    %% The HTTP listener is a *supervised child* of this supervisor (via
    %% ranch:child_spec/5) rather than started imperatively with
    %% cowboy:start_clear/3. That way, if the Ranch listener tree dies,
    %% emquest_sup (one_for_one) relaunches it automatically — the HTTP
    %% endpoint no longer stays down while the node keeps running.
    ListenerChildren =
    case http_enabled() of
        true ->
            Port     = get_port(),
            Dispatch = cowboy_router:compile([
                {'_', [
                    {"/",               emquest_handler, index},
                    {"/query",          emquest_handler, query},
                    {"/media",          emquest_handler, media},
                    {"/media/prepare/:id", emquest_handler, media_prepare},
                    {"/drift",          emquest_handler, drift},
                    {"/filters",        emquest_handler, filters},
                    {"/filters.json",   emquest_handler, filters_json},
                    {"/preview",        emquest_handler, preview},
                    {"/network",        emquest_handler, network},
                    {"/network/peers",  emquest_handler, network_peers},
                    {"/health",         emquest_handler, health},
                    {"/status",         emquest_handler, status},
                    {"/admin",          emquest_handler, admin_index},
                    {"/admin/me",       emquest_handler, admin_me},
                    {"/admin/nav",      emquest_handler, admin_nav},
                    {"/admin/peers",    emquest_handler, admin_peers},
                    {"/admin/ban",      emquest_handler, admin_ban},
                    {"/admin/unban",    emquest_handler, admin_unban},
                    {"/admin/trust",    emquest_handler, admin_trust},
                    {"/admin/reports",  emquest_handler, admin_reports},
                    {"/report",         emquest_handler, report},
                    {"/favicon.ico",    cowboy_static,   {priv_file, emquest, "static/favicon.ico"}},
                    {"/static/[...]",   cowboy_static,   {priv_dir,  emquest, "static",
                                                          [{mimetypes, ?MODULE, mime}]}}
                ]}
            ]),
            %% `idle_timeout' raised from cowboy's 60s default: `/query'
            %% holds the connection open (no bytes sent) while the
            %% `rerank' phase's `agent_judge' waits on the HF cross-encoder
            %% to score the top-N items — that can take tens of seconds.
            %% The rerank/select meta-agents each still fall back on their
            %% own bounded timeout well under this; this only keeps the
            %% *connection* alive long enough for that fallback to
            %% reach the client instead of the socket being cut first.
            io:format("[emquest] HTTP listening on http://localhost:~p~n", [Port]),
            io:format("[emquest] Shell: emquest_cli:query(\"...\").~n"),
            [ranch:child_spec(emquest_listener,
                ranch_tcp, [{port, Port}],
                cowboy_clear,
                #{env => #{dispatch => Dispatch}, idle_timeout => 120000})];
        false ->
            io:format("[emquest] HTTP disabled — shell only~n"),
            io:format("[emquest] Shell: emquest_cli:query(\"...\").~n"),
            []
    end,
    PopChild = #{
        id       => emquest_pop,
        start    => {emquest_pop, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [emquest_pop]
    },
    LibrarianChild = #{
        id       => em_librarian,
        start    => {em_librarian, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [em_librarian]
    },
    HealthChild = #{
        id       => emquest_health,
        start    => {emquest_health, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [emquest_health]
    },
    %% before the encoder, which calls it; the shutdown time lets it kill
    %% its external program
    StridonChild = #{
        id       => emquest_stridon,
        start    => {emquest_stridon, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [emquest_stridon]
    },
    EncoderChild = #{
        id       => emquest_encoder,
        start    => {emquest_encoder, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => worker,
        modules  => [emquest_encoder]
    },
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          ListenerChildren ++ [PopChild, LibrarianChild, HealthChild, StridonChild, EncoderChild]}}.

%%====================================================================
%% Internal
%%====================================================================

%% @doc MIME types for cowboy_static. cow_mimetypes doesn't know `.mjs`
%% (ES module) or `.wasm`, so it serves them as application/octet-stream —
%% which browsers refuse to import as modules / streaming-compile. Map those
%% explicitly (needed by the on-device STT: transformers.js + onnxruntime-web),
%% and fall back to cow_mimetypes for everything else.
-spec mime(binary()) -> {binary(), binary(), []}.
mime(Path) ->
    case filename:extension(Path) of
        <<".mjs">>  -> {<<"text">>, <<"javascript">>, []};
        <<".js">>   -> {<<"text">>, <<"javascript">>, []};
        <<".wasm">> -> {<<"application">>, <<"wasm">>, []};
        _           -> cow_mimetypes:all(Path)
    end.

%% @private
%% @doc Returns `true' if HTTP mode is enabled.
%%
%% Mirrors {@link emquest_app:http_enabled/0}. Duplicated here to
%% avoid a cross-module call during supervisor `init/1'.
%% @end
-spec http_enabled() -> boolean().
http_enabled() ->
    case os:getenv("EMQUEST_HTTP") of
        "false" -> false;
        "0"     -> false;
        _       ->
            application:get_env(emquest, http, true)
    end.

%% @private
%% @doc Returns the configured HTTP port, defaulting to 8079.
%% @end
-spec get_port() -> inet:port_number().
get_port() ->
    case application:get_env(emquest, port) of
        {ok, P} -> P;
        _       -> 8079
    end.
