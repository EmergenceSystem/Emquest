%%%-------------------------------------------------------------------
%%% @doc emquest_wiki - the French Wikipedia articles for a query.
%%%
%%% Run in parallel with the search so the article's sentences can feed
%%% the summary evidence. `start/1' spawns a worker that chooses up to
%%% two articles, fetches their plain-text extracts and answers
%%% `{wiki, Ref, [cand()]}' (`[]' on any failure). `await/2' collects the
%%% answer by a deadline and leaves nothing in the caller's mailbox.
%%%
%%% Choosing: two searches, one with the content words and one with the
%%% query as typed, and the closeness in meaning (sentence encoder) of the
%%% query to each article's title and first sentence. The three orders are
%%% merged by reciprocal rank. Without the encoder, the two searches decide
%%% and a title must name a subject word. On 60 questions, the sentences
%%% kept in the end held the answer 42 times, against 24 for the
%%% best-matching title and the first sentences of its article.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_wiki).

-export([start/1, await/2, rank_articles/3, parse_search/1, parse_extract/1,
         article_url/1, search_terms/1, remaining/2]).
-export([fetch/3]).
%% Test hook: run an arbitrary fun in the worker.
-export([start_with/1]).

-type handle() :: {reference(), pid()}.
-export_type([handle/0]).

-define(BASE_URL, "https://fr.wikipedia.org/w/api.php").
-define(WIKI_URL, <<"https://fr.wikipedia.org/wiki/">>).
-define(USER_AGENT, "Emquest/1.0 (+https://emergence.roques.me)").
-define(SEARCH_LIMIT, 10).
%% articles used
-define(ARTICLES, 2).
%% an article less close to the query than this is off topic
-define(MIN_CLOSE, 0.35).
%% works named like their subject
-define(WORK, "\\((film|album|roman|chanson|mini-série|série|bateau|téléfilm|jeu|single|EP|bande dessinée|homonymie)"/utf8).
%% time kept for the extracts when the encoder is slow
-define(EXTRACT_MS, 1000).
-define(RETRY_MS, 300).
-define(SENTENCES, 60).
-define(IGNORED, [<<"histoire">>, <<"origine">>]).

-type article() :: {Title :: binary(), Intro :: binary()}.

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
                           + emconf:get_int("evidence", "wiki_timeout_ms", 6000),
            start_with(fun() -> fetch(Query, Deadline, encoder()) end);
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

%% @doc Titles of the articles found by the two searches, best first, at
%% most ?ARTICLES. Close is each title's closeness in meaning to the query,
%% or `none' without an encoder; then Subject words must appear in a title.
-spec rank_articles([article()], [article()], {close, #{binary() => float()}} | {subject, [binary()]}) ->
          [binary()].
rank_articles(ByTerms, ByQuery, How) ->
    A = [T || {T, _} <- ByTerms],
    B = [T || {T, _} <- ByQuery],
    Titles = lists:uniq(A ++ B),
    Orders = case How of
                 {close, Close} ->
                     [A, B, lists:sort(fun(X, Y) -> maps:get(X, Close) >= maps:get(Y, Close) end, Titles)];
                 {subject, _} -> [A, B]
             end,
    Scored = [{-lists:sum([1 / (1 + I) || O <- Orders, {I, X} <- lists:enumerate(0, O), X =:= T]), N, T}
              || {N, T} <- lists:enumerate(Titles)],
    {Main, Works} = lists:partition(fun({_, _, T}) -> not work(T) end, lists:sort(Scored)),
    [T || {_, _, T} <- lists:sublist(Main ++ Works, ?ARTICLES), on_topic(T, How)].

work(Title) -> re:run(Title, <<?WORK>>, [unicode]) =/= nomatch.

on_topic(T, {close, Close}) -> maps:get(T, Close) >= ?MIN_CLOSE;
on_topic(T, {subject, Subject}) ->
    Ws = emquest_evidence:words(T),
    lists:any(fun(W) -> lists:member(W, Ws) end, Subject -- ?IGNORED).

%% @doc Articles of a search answer in search order, disambiguation pages
%% left out; `busy' when Wikipedia reports an error (search overloaded).
-spec parse_search(binary()) -> [article()] | busy.
parse_search(Body) ->
    try json:decode(Body) of
        #{<<"error">> := _} -> busy;
        #{<<"query">> := #{<<"pages">> := Pages}} ->
            Found = [{I, T, maps:get(<<"extract">>, P, <<>>)}
                     || P = #{<<"index">> := I, <<"title">> := T} <- maps:values(Pages),
                        not is_map_key(<<"pageprops">>, P)],
            [{T, Intro} || {_, T, Intro} <- lists:sort(Found)];
        _ -> []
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

%% The encode fun, or `none' when the encoder is off.
encoder() ->
    case emquest_encoder:enabled() of
        true -> fun emquest_encoder:embed_many/2;
        false -> none
    end.

%% @doc Sentences of the chosen articles, best article first. Encode is
%% called with the texts and a time limit in ms.
-spec fetch(binary(), integer(), none | fun(([binary()], pos_integer()) -> {ok, [[float()]]} | error)) ->
          [emquest_evidence:cand()].
fetch(Query, Deadline, Encode) ->
    case search_terms(Query) of
        [] -> [];
        Terms ->
            Joined = iolist_to_binary(lists:join(<<" ">>, Terms)),
            [ByTerms, ByQuery] = parallel(fun(Q) -> search(Q, Deadline, 1) end, [Joined, Query]),
            How = case closeness(Query, lists:uniq(ByTerms ++ ByQuery), Deadline, Encode) of
                      {ok, Close} -> {close, Close};
                      error -> {subject, emquest_evidence:words(Query)}
                  end,
            Articles = parallel(fun(T) -> article(T, Deadline) end, rank_articles(ByTerms, ByQuery, How)),
            %% positions run on from one article to the next
            [C#{pos => I} || {I, C} <- lists:enumerate(0, lists:append(Articles))]
    end.

%% Results in order; `[]' for a call that failed. The callers are linked so
%% that they end with the worker.
parallel(Fun, Args) ->
    Self = self(),
    Refs = [begin
                Ref = make_ref(),
                spawn_link(fun() -> Self ! {Ref, try Fun(A) catch _:_ -> [] end} end),
                Ref
            end || A <- Args],
    [receive {Ref, R} -> R end || Ref <- Refs].

closeness(_Query, _Found, _Deadline, none) -> error;
closeness(_Query, [], _Deadline, _Encode) -> error;
closeness(Query, Found, Deadline, Encode) ->
    Texts = [begin
                 First = lists:sublist(emquest_evidence:sentences(Intro), 1),
                 iolist_to_binary([T, <<". ">>, First])
             end || {T, Intro} <- Found],
    Limit = remaining(Deadline - ?EXTRACT_MS, erlang:monotonic_time(millisecond)),
    case catch Encode([Query | Texts], Limit) of
        {ok, [Q | Vs]} when length(Vs) =:= length(Found) ->
            {ok, maps:from_list([{T, em_vec:cosine(Q, V)} || {{T, _}, V} <- lists:zip(Found, Vs)])};
        _ -> error
    end.

search(Text, Deadline, Retries) ->
    Qs = [{"action", "query"}, {"generator", "search"}, {"gsrsearch", binary_to_list(Text)},
          {"gsrlimit", integer_to_list(?SEARCH_LIMIT)}, {"prop", "extracts|pageprops"},
          {"exintro", "1"}, {"explaintext", "1"}, {"exlimit", "max"},
          {"ppprop", "disambiguation"}, {"format", "json"}],
    case http_get(Qs, Deadline) of
        {ok, Body} ->
            case parse_search(Body) of
                busy when Retries > 0 ->
                    timer:sleep(?RETRY_MS),
                    search(Text, Deadline, Retries - 1);
                busy -> [];
                Found -> Found
            end;
        error -> []
    end.

article(Title, Deadline) ->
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
