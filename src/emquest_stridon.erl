%%%-------------------------------------------------------------------
%%% @doc emquest_stridon - sentence vectors from a `stridon embed' child.
%%%
%%% Owns one long-lived external program, started on the first request:
%%% `<stridon_bin> embed <stridon_model>' (`[evidence]' keys). It speaks a
%%% binary protocol on stdin/stdout, little endian:
%%%
%%% ```
%%% request: u32 count, then per text u32 n and n i32 token ids
%%% reply:   u32 count, u32 dim, then count x dim f32 (unit vectors)
%%% '''
%%%
%%% Any failure (the program exits, misses the deadline, or sends a
%%% malformed or unasked reply) answers `error', and the child is killed,
%%% so what it may still send is never read as the answer to the next
%%% request. The next request starts a new child; after ?MAX_FAILURES
%%% failures without a success in between, requests answer `error' at once
%%% for ?PAUSE_MS, then one more is tried.
%%%
%%% Lack of time is not a failure. A request that even a fast child could
%%% not finish in time is not sent, and a missed deadline counts only when a
%%% slow but healthy child would have met it. Both answer `late'.
%%%
%%% The server never blocks on the child, so a shutdown is handled at once
%%% even during a request: `terminate/2' kills the child and waits for its
%%% end (closing the port would leave a busy or hung child running).
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_stridon).
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0, start_link/1, configured/0, embed/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-export_type([command/0]).

-define(MAX_TEXTS, 256).
-define(MAX_DIM, 4096).
-define(MAX_FAILURES, 3).
-define(PAUSE_MS, 60000).
%% longest wait for one reply, whatever the caller's deadline
-define(REPLY_MAX_MS, 30000).
%% longest wait for a killed child's end
-define(KILL_WAIT_MS, 1000).
%% Measured on the Pi 4 with stridon's MiniLM model: at best 1.2 ms per token
%% in large requests, at least 23 ms for a very short one; at worst (idle CPU
%% clock, other load) 1.2 s for 320 tokens, 2.7 s for 800, 2.9 s for 2048.
%% A new child adds about 0.1 s.
%% Below MIN_MS a request cannot succeed (a killed child for nothing) ...
-define(MIN_MS(Tokens), (100 + (Tokens) * 6 div 5)).
%% ... and a healthy child takes at most HEALTHY_MS.
-define(HEALTHY_MS(Tokens), (500 + (Tokens) * 3)).

-type command() :: {Bin :: file:filename(), Model :: file:filename()}.

-record(req, {from :: gen_server:from(),
              count :: pos_integer(),
              deadline :: integer() | infinity,
              %% a healthy child has the time to answer
              enough :: boolean(),
              buf = <<>> :: binary(),
              timer :: reference()}).
-record(st, {command :: command() | undefined,
             %% running child: its port and OS pid
             child :: {port(), non_neg_integer()} | undefined,
             req :: #req{} | undefined,
             failures = 0 :: non_neg_integer(),
             retry_at :: integer() | undefined,
             pause_ms :: pos_integer(),
             reply_max_ms :: pos_integer(),
             kill :: fun((non_neg_integer()) -> term())}).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

%% @doc Options (test hooks): `pause_ms', `reply_max_ms', `kill' (fun(OsPid)).
-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% @doc The configured program and model, when both are set and present.
-spec configured() -> command() | undefined.
configured() ->
    Bin = emconf:get_string("evidence", "stridon_bin", ""),
    Model = emconf:get_string("evidence", "stridon_model", ""),
    case Bin =/= "" andalso Model =/= ""
         andalso filelib:is_regular(Bin) andalso filelib:is_regular(Model) of
        true -> {Bin, Model};
        false -> undefined
    end.

%% @doc Vectors of at most ?MAX_TEXTS texts, each given as its token ids
%% (i32 little endian). Deadline is in monotonic milliseconds; `late' when
%% there is, or was, not enough time before it.
-spec embed(command(), [binary()], integer() | infinity) -> {ok, [[float()]]} | late | error.
embed(_Command, [], _Deadline) ->
    {ok, []};
embed(Command, Texts, Deadline) ->
    Count = length(Texts),
    case Count =< ?MAX_TEXTS andalso not lists:member(<<>>, Texts) of
        false -> error;
        true ->
            Body = [[<<(byte_size(Ids) div 4):32/little>>, Ids] || Ids <- Texts],
            Tokens = iolist_size(Texts) div 4,
            %% no call timeout: the server answers by the deadline
            try gen_server:call(?MODULE, {embed, Command, {Count, Tokens, Body}, Deadline}, infinity) of
                {ok, Dim, Bin} -> vectors(Dim, Bin);
                Other -> Other
            catch _:_ -> error
            end
    end.

%%====================================================================
%% gen_server
%%====================================================================

init(Opts) ->
    process_flag(trap_exit, true),
    case {emconf:get_string("evidence", "stridon_bin", ""), configured()} of
        {[_ | _], undefined} ->
            ?LOG_WARNING("[emquest_stridon] stridon_bin or stridon_model missing: not used");
        _ -> ok
    end,
    {ok, #st{pause_ms = maps:get(pause_ms, Opts, ?PAUSE_MS),
             reply_max_ms = maps:get(reply_max_ms, Opts, ?REPLY_MAX_MS),
             kill = maps:get(kill, Opts, fun os_kill/1)}}.

%% Requests come from one process, one at a time: a new one during another
%% means that the first caller died.
handle_call({embed, _, _, _} = Msg, From, S = #st{req = #req{}}) ->
    handle_call(Msg, From, fail(caller_gone, S));
handle_call({embed, Command, _, _} = Msg, From, S = #st{command = Old}) when Command =/= Old ->
    handle_call(Msg, From, (stop_child(S))#st{command = Command, failures = 0, retry_at = undefined});
handle_call({embed, _, {Count, Tokens, Body}, Deadline}, From, S = #st{retry_at = RetryAt}) ->
    Now = now_ms(),
    if
        %% an integer is smaller than the atom infinity
        Deadline < Now + ?MIN_MS(Tokens) -> {reply, late, S};
        RetryAt =/= undefined, Now < RetryAt -> {reply, error, S};
        true ->
            End = min(Deadline, Now + S#st.reply_max_ms),
            Timer = erlang:start_timer(End, self(), deadline, [{abs, true}]),
            S1 = S#st{req = #req{from = From, count = Count, deadline = Deadline,
                                 enough = End - Now >= ?HEALTHY_MS(Tokens), timer = Timer}},
            {noreply, send([<<Count:32/little>>, Body], S1)}
    end;
handle_call(_, _, S) -> {reply, error, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({Port, {data, _}}, S = #st{child = {Port, _}, req = undefined}) ->
    {noreply, fail(unasked_output, S)};
handle_info({Port, {data, D}}, S = #st{child = {Port, _}, req = R = #req{buf = Buf}}) ->
    {noreply, received(S#st{req = R#req{buf = <<Buf/binary, D/binary>>}})};
handle_info({Port, {exit_status, Status}}, S = #st{child = {Port, _}, req = Req}) ->
    S1 = S#st{child = undefined},
    case Req of
        undefined ->
            ?LOG_WARNING("[emquest_stridon] child exited while idle (status ~p)", [Status]),
            {noreply, S1};
        _ -> {noreply, fail({exit_status, Status}, S1)}
    end;
%% the pipe broke: the program may still run
handle_info({'EXIT', Port, Why}, S = #st{child = {Port, _}}) ->
    {noreply, fail({port, Why}, S)};
handle_info({timeout, Timer, deadline}, S = #st{req = Req = #req{timer = Timer}}) ->
    Reply = case now_ms() >= Req#req.deadline of
                true -> late;
                false -> error
            end,
    S1 = done(Reply, stop_child(S)),
    case Req#req.enough of
        true -> {noreply, fail(deadline, S1)};
        false ->
            ?LOG_WARNING("[emquest_stridon] child too slow for a short deadline"),
            {noreply, S1}
    end;
%% leftovers of an earlier child or timer
handle_info(_, S) -> {noreply, S}.

terminate(_Why, S) ->
    _ = stop_child(S),
    ok.

%%====================================================================
%% Internal
%%====================================================================

now_ms() -> erlang:monotonic_time(millisecond).

send(Request, S = #st{child = undefined, command = {Bin, Model}}) ->
    try open_port({spawn_executable, Bin},
                  [{args, ["embed", Model]}, binary, stream, use_stdio, exit_status]) of
        Port ->
            case erlang:port_info(Port, os_pid) of
                {os_pid, OsPid} -> send(Request, S#st{child = {Port, OsPid}});
                undefined -> fail(not_started, S)
            end
    catch
        error:Why -> fail({not_started, Why}, S)
    end;
send(Request, S = #st{child = {Port, _}}) ->
    try port_command(Port, Request, [nosuspend]) of
        true -> S;
        false -> fail(not_reading, S)
    catch
        error:Why -> fail({port, Why}, S)
    end.

received(S = #st{req = #req{count = Count, buf = Buf}}) ->
    case Buf of
        <<Count:32/little, Dim:32/little, Vectors/binary>> when Dim > 0, Dim =< ?MAX_DIM ->
            Need = Count * Dim * 4,
            if
                byte_size(Vectors) < Need -> S;
                byte_size(Vectors) =:= Need -> done({ok, Dim, Vectors}, S#st{failures = 0, retry_at = undefined});
                true -> fail(bad_reply, S)
            end;
        _ when byte_size(Buf) < 8 -> S;
        _ -> fail(bad_reply, S)
    end.

%% Answer the request, if there is one.
done(_, S = #st{req = undefined}) -> S;
done(Reply, S = #st{req = #req{from = From, timer = Timer}}) ->
    _ = erlang:cancel_timer(Timer),
    gen_server:reply(From, Reply),
    S#st{req = undefined}.

fail(Why, S0) ->
    S = #st{failures = N, pause_ms = Pause} = done(error, stop_child(S0)),
    ?LOG_WARNING("[emquest_stridon] child failed: ~p", [Why]),
    RetryAt = case N + 1 >= ?MAX_FAILURES of
                  true -> now_ms() + Pause;
                  false -> undefined
              end,
    S#st{failures = N + 1, retry_at = RetryAt}.

%% Kill the child and wait for its end, unless it has already exited (its
%% OS pid may then belong to another process).
stop_child(S = #st{child = undefined}) -> S;
stop_child(S = #st{child = {Port, OsPid}, kill = Kill}) ->
    receive
        {Port, {exit_status, _}} -> ok
    after 0 ->
        case try_kill(Kill, OsPid) of
            ok -> ok;
            %% no descriptor left: closing the port gives some back
            error -> close(Port), try_kill(Kill, OsPid)
        end,
        %% a closed port (also by a broken pipe) reports no exit status
        Wait = case erlang:port_info(Port) of
                   undefined -> 0;
                   _ -> ?KILL_WAIT_MS
               end,
        receive
            {Port, {exit_status, _}} -> ok
        after Wait -> ok
        end
    end,
    close(Port),
    S#st{child = undefined}.

close(Port) ->
    try port_close(Port) catch error:badarg -> true end.

%% os:cmd/1 raises when it cannot open a port.
try_kill(Kill, OsPid) ->
    try Kill(OsPid), ok
    catch
        _:Why ->
            ?LOG_WARNING("[emquest_stridon] cannot kill child ~p: ~p", [OsPid, Why]),
            error
    end.

os_kill(OsPid) -> os:cmd("kill -KILL " ++ integer_to_list(OsPid)).

vectors(Dim, Bin) ->
    Vs = [[X || <<X:32/float-little>> <= V] || <<V:(Dim * 4)/binary>> <= Bin],
    %% a NaN or an infinity does not match as a float
    case lists:all(fun(V) -> length(V) =:= Dim end, Vs) of
        true -> {ok, Vs};
        false -> error
    end.
