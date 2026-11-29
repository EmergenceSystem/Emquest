%%%-------------------------------------------------------------------
%%% @doc emquest_wiki - the French Wikipedia main article for a query.
%%%
%%% Run in parallel with the search so the article's sentences can feed
%%% the summary evidence. `start/1' spawns a worker that searches, picks
%%% the best-named article, fetches its plain-text extract and answers
%%% `{wiki, Ref, [cand()]}' (`[]' on any failure). `await/2' collects the
%%% answer by a deadline and leaves nothing in the caller's mailbox.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_wiki).

-export([start/1, await/2, best_article/2, parse_search/1, parse_extract/1,
         article_url/1, search_terms/1, remaining/2]).
%% Test hook: run an arbitrary fun in the worker.
-export([start_with/1]).

-type handle() :: {reference(), pid()}.
-export_type([handle/0]).

-define(BASE_URL, "https://fr.wikipedia.org/w/api.php").
-define(WIKI_URL, <<"https://fr.wikipedia.org/wiki/">>).
-define(USER_AGENT, "Emquest/1.0 (+https://emergence.roques.me)").
-define(SEARCH_LIMIT, 5).
-define(SENTENCES, 60).
-define(IGNORED, [<<"histoire">>, <<"origine">>]).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

%% @doc Start the fetch for Query; `disabled' when `[evidence] wiki' is off.
-spec start(binary()) -> handle() | disabled.
start(Query) ->
    case emconf:get_bool("evidence", "wiki", true) of
        true ->
            %% one budget from here for search + extract together
            Deadline = erlang:monotonic_time(millisecond)
                           + emconf:get_int("evidence", "wiki_timeout_ms", 3000),
            start_with(fun() -> fetch(Query, Deadline) end);
        false -> disabled
    end.

%% @doc Run Fun in a worker; its result is sent to the handle's alias.
-spec start_with(fun(() -> [emquest_evidence:cand()])) -> handle().
start_with(Fun) ->
    Ref = alias([reply]),
    Pid = spawn(fun() ->
                    Cands = try Fun() catch _:_ -> [] end,
                    Ref ! {wiki, Ref, Cands}
                end),
    {Ref, Pid}.

%% @doc Wait until Deadline (erlang:monotonic_time(millisecond)); `[]' on
%% timeout, where the worker is killed. The alias is dropped afterwards, so
%% a late answer is discarded and no message stays in the mailbox.
%% `{done, Cands}' (already awaited by the caller) answers itself.
-spec await(handle() | disabled | {done, [emquest_evidence:cand()]}, integer()) -> [emquest_evidence:cand()].
await(disabled, _Deadline) -> [];
await({done, Cands}, _Deadline) -> Cands;
await({Ref, Pid}, Deadline) ->
    Wait = erlang:max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {wiki, Ref, Cands} ->
            unalias(Ref),
            Cands
    after Wait ->
        exit(Pid, kill),
        unalias(Ref),
        %% an answer may have landed between the timeout and unalias/1
        receive {wiki, Ref, Late} -> Late after 0 -> [] end
    end.

%% @doc Of the article titles (search order), the one naming the most
%% subject words (those already run through emquest_evidence:words/1;
%% "histoire" and "origine" left out). Titles naming none are rejected.
%% Ties: no "(...)" qualifier first, then the shorter title, then search
%% order.
-spec best_article([binary()], [binary()]) -> {ok, binary()} | none.
best_article(Titles, Subject0) ->
    Subject = [W || W <- Subject0, not lists:member(W, ?IGNORED)],
    Scored = [begin
                  TW = emquest_evidence:words(T),
                  {length([W || W <- Subject, lists:member(W, TW)]),
                   main_article(T), -length(TW), -I, T}
              end || {I, T} <- lists:enumerate(Titles)],
    case lists:reverse(lists:sort([X || X = {H, _, _, _, _} <- Scored, H > 0])) of
        [{_, _, _, _, T} | _] -> {ok, T};
        [] -> none
    end.

main_article(Title) ->
    case binary:match(Title, <<"(">>) of
        nomatch -> 1;
        _ -> 0
    end.

-spec parse_search(binary()) -> [binary()].
parse_search(Body) ->
    try
        #{<<"query">> := #{<<"search">> := Hits}} = json:decode(Body),
        [T || #{<<"title">> := T} <- Hits]
    catch _:_ -> []
    end.

-spec parse_extract(binary()) -> binary().
parse_extract(Body) ->
    try
        #{<<"query">> := #{<<"pages">> := Pages}} = json:decode(Body),
        case maps:values(Pages) of
            [#{<<"extract">> := E} | _] when is_binary(E) -> E;
            _ -> <<>>
        end
    catch _:_ -> <<>>
    end.

-spec article_url(binary()) -> binary().
article_url(Title) ->
    Underscored = binary:replace(Title, <<" ">>, <<"_">>, [global]),
    <<(?WIKI_URL)/binary, (iolist_to_binary(uri_string:quote(Underscored)))/binary>>.

%%--------------------------------------------------------------------
%% Worker
%%--------------------------------------------------------------------

%% @doc Content words of the query as typed (lowercase, accents kept, no
%% stop words, no trailing-s stem): what Wikipedia's search indexes.
-spec search_terms(binary()) -> [binary()].
search_terms(Query) ->
    Raw = re:split(string:lowercase(Query), "[^\\p{L}\\p{N}]+",
                   [unicode, ucp, {return, binary}]),
    uniq([W || W <- Raw, emquest_evidence:words(W) =/= []]).

uniq(L) -> uniq(L, []).
uniq([], Acc) -> lists:reverse(Acc);
uniq([H | T], Acc) ->
    case lists:member(H, Acc) of
        true -> uniq(T, Acc);
        false -> uniq(T, [H | Acc])
    end.

%% @doc Milliseconds left until Deadline, at least 1 (httpc needs a
%% positive timeout).
-spec remaining(integer(), integer()) -> pos_integer().
remaining(Deadline, Now) -> erlang:max(1, Deadline - Now).

fetch(Query, Deadline) ->
    Subject = emquest_evidence:words(Query),
    case search_terms(Query) of
        [] -> [];
        Terms ->
            SearchQs = [{"action", "query"}, {"list", "search"},
                        {"srsearch", binary_to_list(iolist_to_binary(lists:join(<<" ">>, Terms)))},
                        {"srlimit", integer_to_list(?SEARCH_LIMIT)}, {"format", "json"}],
            case http_get(SearchQs, Deadline) of
                {ok, Body} ->
                    case best_article(parse_search(Body), Subject) of
                        {ok, Title} -> article(Title, Deadline);
                        none -> []
                    end;
                error -> []
            end
    end.

article(Title, Deadline) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true -> [];
        false -> article_fetch(Title, Deadline)
    end.

article_fetch(Title, Deadline) ->
    Qs = [{"action", "query"}, {"prop", "extracts"}, {"explaintext", "1"},
          {"redirects", "1"}, {"format", "json"},
          {"titles", binary_to_list(Title)}],
    case http_get(Qs, Deadline) of
        {ok, Body} ->
            Url = article_url(Title),
            Sents = lists:sublist(emquest_evidence:sentences(parse_extract(Body)), ?SENTENCES),
            [#{text => S, title => Title, url => Url, source => <<"wikipedia">>,
               title_only => false, pos => I}
             || {I, S} <- lists:enumerate(0, Sents)];
        error -> []
    end.

http_get(Params, Deadline) ->
    Base = application:get_env(emquest, evidence_wiki_url, ?BASE_URL),
    Timeout = remaining(Deadline, erlang:monotonic_time(millisecond)),
    Url = Base ++ "?" ++ uri_string:compose_query(utf8_params(Params)),
    Ssl = [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
           {customize_hostname_check,
            [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
    Req = {Url, [{"user-agent", ?USER_AGENT}]},
    try httpc:request(get, Req, [{timeout, Timeout}, {ssl, Ssl}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Body}} -> {ok, Body};
        _ -> error
    catch _:_ -> error
    end.

utf8_params(Params) ->
    [{K, unicode:characters_to_list(list_to_binary(V), utf8)} || {K, V} <- Params].
