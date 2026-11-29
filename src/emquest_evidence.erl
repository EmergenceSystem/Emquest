%%%-------------------------------------------------------------------
%%% @doc emquest_evidence - picks the sentences a small LLM summarises.
%%%
%%% Pure. Turns search items (and later Wikipedia sentences) into
%%% sentence candidates, ranks them by closeness to the query (lexical
%%% idf-weighted overlap, or encoder cosine when an encode fun is
%%% given), keeps at most `per_page' per URL, drops near-duplicates and
%%% stops at a token budget. Headlines (title-only candidates) rank
%%% after real sentences.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_evidence).

-export([words/1, sentences/1, candidates_from_items/1,
         select/3, to_json/1, build/4, opts/0]).

-export_type([cand/0, entry/0]).

-type cand() :: #{text := binary(), title := binary(), url := binary(),
                  source := binary(), title_only := boolean(),
                  pos := non_neg_integer()}.
-type entry() :: #{n := pos_integer(), text := binary(), url := binary(),
                   title := binary(), source := binary()}.

-define(JACCARD_DUP, 0.8).
-define(COSINE_DUP, 0.92).
-define(MIN_SIM, 0.3).
-define(MAX_ENCODED, 40).
-define(MIN_SENTENCE_BYTES, 20).
-define(WIKI, <<"wikipedia">>).
-define(WIKI_LEAD, 6).

-define(STOP, [
    %% French
    <<"les">>, <<"des">>, <<"une">>, <<"est">>, <<"sont">>, <<"quoi">>,
    <<"comment">>, <<"pourquoi">>, <<"quel">>, <<"quelle">>, <<"quels">>,
    <<"quelles">>, <<"qui">>, <<"que">>, <<"quand">>, <<"combien">>,
    <<"dans">>, <<"pour">>, <<"par">>, <<"sur">>, <<"avec">>, <<"sans">>,
    <<"sous">>, <<"chez">>, <<"vers">>, <<"entre">>, <<"depuis">>,
    <<"mais">>, <<"donc">>, <<"car">>, <<"ces">>, <<"cet">>, <<"cette">>,
    <<"ses">>, <<"leur">>, <<"leurs">>, <<"mon">>, <<"ton">>, <<"son">>,
    <<"nos">>, <<"vos">>, <<"nous">>, <<"vous">>, <<"ils">>, <<"elle">>,
    <<"elles">>, <<"eux">>, <<"lui">>, <<"aux">>, <<"ont">>, <<"avoir">>,
    <<"etre">>, <<"fait">>, <<"faire">>, <<"suis">>, <<"etait">>,
    <<"etaient">>, <<"sera">>, <<"pas">>, <<"plus">>,
    <<"moins">>, <<"tres">>, <<"aussi">>, <<"tout">>, <<"tous">>,
    <<"toute">>, <<"toutes">>, <<"autre">>, <<"autres">>, <<"cela">>,
    <<"ceci">>, <<"dont">>, <<"alors">>, <<"ainsi">>, <<"puis">>,
    <<"encore">>, <<"bien">>, <<"selon">>,
    %% English
    <<"what">>, <<"how">>, <<"why">>, <<"which">>, <<"who">>, <<"whom">>,
    <<"when">>, <<"where">>, <<"whose">>, <<"are">>, <<"was">>, <<"were">>,
    <<"the">>, <<"and">>, <<"for">>, <<"with">>, <<"from">>, <<"into">>,
    <<"that">>, <<"this">>, <<"these">>, <<"those">>, <<"there">>,
    <<"their">>, <<"has">>, <<"have">>, <<"had">>, <<"been">>, <<"will">>,
    <<"would">>, <<"can">>, <<"could">>, <<"should">>, <<"does">>,
    <<"did">>, <<"not">>, <<"but">>, <<"its">>, <<"you">>, <<"your">>,
    <<"about">>, <<"than">>, <<"then">>, <<"also">>, <<"all">>, <<"any">>
]).

%%--------------------------------------------------------------------
%% Words
%%--------------------------------------------------------------------

%% @doc Significant words of a text: lowercase, accents folded, no stop
%% words, no word under 3 chars, a trailing s/x stripped from words over
%% 4 chars; unique, in order of first appearance.
-spec words(binary()) -> [binary()].
words(Text) when is_binary(Text) ->
    Folded = fold(Text),
    Raw = re:split(Folded, "[^\\p{L}\\p{N}]+", [unicode, ucp, {return, binary}]),
    uniq([stem(W) || W <- Raw, byte_size(W) >= 3, not lists:member(W, ?STOP)]).

fold(Text) ->
    Lower = string:lowercase(Text),
    Nfd = unicode:characters_to_nfd_binary(Lower),
    NoMarks = re:replace(Nfd, "\\p{Mn}+", "", [global, unicode, ucp, {return, binary}]),
    Ligatures = [{<<"œ"/utf8>>, <<"oe">>}, {<<"æ"/utf8>>, <<"ae">>}, {<<"ß"/utf8>>, <<"ss">>}],
    lists:foldl(fun({From, To}, Acc) -> binary:replace(Acc, From, To, [global]) end,
                NoMarks, Ligatures).

stem(W) when byte_size(W) > 4 ->
    case binary:last(W) of
        C when C =:= $s; C =:= $x -> binary:part(W, 0, byte_size(W) - 1);
        _ -> W
    end;
stem(W) -> W.

uniq(L) -> uniq(L, #{}, []).
uniq([], _, Acc) -> lists:reverse(Acc);
uniq([H | T], Seen, Acc) ->
    case Seen of
        #{H := _} -> uniq(T, Seen, Acc);
        _ -> uniq(T, Seen#{H => true}, [H | Acc])
    end.

%%--------------------------------------------------------------------
%% Sentences
%%--------------------------------------------------------------------

%% @doc Sentences of a text: split after `. ! ?' followed by a space and
%% an uppercase letter or digit, or at a newline; trimmed; pieces under
%% 20 bytes and MediaWiki heading lines dropped.
-spec sentences(binary()) -> [binary()].
sentences(Text) when is_binary(Text) ->
    Pieces = re:split(Text, "(?<=[.!?])\\s+(?=[\\p{Lu}\\d])|\\n+",
                      [unicode, ucp, {return, binary}]),
    [S || P <- Pieces,
          S <- [string:trim(P)],
          byte_size(S) >= ?MIN_SENTENCE_BYTES,
          not heading(S)].

heading(S) -> re:run(S, "^=+.*=+$", [unicode]) =/= nomatch.

%%--------------------------------------------------------------------
%% Candidates
%%--------------------------------------------------------------------

%% @doc Candidates from search items (maps with binary keys). Only text
%% items count (same rule as the browser's isTextItem). An item without
%% a body, or whose body is its title, gives one title-only candidate;
%% otherwise one candidate per sentence of the body.
-spec candidates_from_items([map()]) -> [cand()].
candidates_from_items(Items) ->
    {Cands, _} = lists:foldl(fun item_cands/2, {[], 0}, [I || I <- Items, is_map(I), text_item(I)]),
    lists:reverse(Cands).

text_item(I) ->
    case {maps:get(<<"media_type">>, I, undefined), maps:is_key(<<"doc_type">>, I)} of
        {_, true} -> true;
        {undefined, _} -> true;
        {null, _} -> true;
        {<<>>, _} -> true;
        {<<"text">>, _} -> true;
        {<<"document">>, _} -> true;
        _ -> false
    end.

item_cands(I, {Acc, Pos}) ->
    Title = first_text(I, [<<"label">>, <<"title">>]),
    Body = first_text(I, [<<"value">>, <<"resume">>, <<"snippet">>]),
    Url = case maps:get(<<"url">>, I, <<>>) of
              U when is_binary(U) -> U;
              _ -> <<>>
          end,
    Base = #{title => Title, url => Url, source => host(Url)},
    Texts = case same_text(Body, Title) of
                true when Title =:= <<>> -> [];
                true -> [{Title, true}];
                false -> [{S, false} || S <- sentences(Body)]
            end,
    lists:foldl(fun({Text, TitleOnly}, {A, P}) ->
                    {[Base#{text => Text, title_only => TitleOnly, pos => P} | A], P + 1}
                end, {Acc, Pos}, Texts).

same_text(Body, Title) ->
    Body =:= <<>> orelse
        string:lowercase(string:trim(Body)) =:= string:lowercase(string:trim(Title)).

first_text(_, []) -> <<>>;
first_text(I, [K | Ks]) ->
    case maps:get(K, I, <<>>) of
        V when is_binary(V) ->
            case string:trim(V) of
                <<>> -> first_text(I, Ks);
                T -> T
            end;
        _ -> first_text(I, Ks)
    end.

host(Url) ->
    case uri_string:parse(Url) of
        #{host := H} when is_binary(H) -> H;
        _ -> <<>>
    end.

%%--------------------------------------------------------------------
%% Selection
%%--------------------------------------------------------------------

%% @doc Ranks Cands for Query and keeps the best within the budget.
%% Opts: budget (tokens), per_page, mode (lexical | {encoder, EncodeFun}).
-spec select(binary(), [cand()], map()) -> [entry()].
select(Query, Cands, Opts) ->
    Budget = maps:get(budget, Opts, 450),
    PerPage = maps:get(per_page, Opts, 3),
    Items = [#{cand => C, ws => words(<<(maps:get(title, C))/binary, " ", (maps:get(text, C))/binary>>)}
             || C <- Cands],
    {Lead, Rest} = wiki_lead(Items),
    Scored = lexical(words(Query), Rest),
    {Ranked, Dup} =
        case maps:get(mode, Opts, lexical) of
            {encoder, Encode} ->
                case encoded(Query, Scored, Rest, Encode) of
                    {ok, R} -> {R, cosine};
                    error -> {Scored, jaccard}
                end;
            _ -> {Scored, jaccard}
        end,
    Kept = walk(Lead ++ sort(Ranked), Budget, PerPage, Dup),
    number(Kept).

%% The first ?WIKI_LEAD Wikipedia candidates in article order lead the
%% evidence (they are the chosen article); the rest compete by score.
wiki_lead(Items) ->
    Wiki = lists:sort(fun(#{cand := #{pos := A}}, #{cand := #{pos := B}}) -> A =< B end,
                      [I || I = #{cand := #{source := ?WIKI}} <- Items]),
    Lead = [I#{lead => true} || I <- lists:sublist(Wiki, ?WIKI_LEAD)],
    LeadKeys = sets:from_list([key(I) || I <- Lead]),
    {Lead, [I || I <- Items, not sets:is_element(key(I), LeadKeys)]}.

key(#{cand := #{url := U, pos := P}}) -> {U, P}.

%% Items with their lexical score, those scoring 0 dropped.
lexical(QWords, Items) ->
    N = length(Items),
    Df = lists:foldl(fun(#{ws := Ws}, Acc) ->
                         lists:foldl(fun(W, A) -> maps:update_with(W, fun(X) -> X + 1 end, 1, A) end, Acc, Ws)
                     end, #{}, Items),
    Idf = fun(W) -> math:log(1 + N / max(1, maps:get(W, Df, 0))) end,
    Total = lists:sum([Idf(W) || W <- QWords]),
    case Total > 0 of
        false -> [];
        true ->
            [I#{score => Hit / Total}
             || I = #{ws := Ws} <- Items,
                Hit <- [lists:sum([Idf(W) || W <- QWords, lists:member(W, Ws)])],
                Hit > 0]
    end.

%% Encoder mode: the lexical top ?MAX_ENCODED (Wikipedia candidates
%% compete with their lexical score, 0 when none) scored by cosine to the query, those under ?MIN_SIM dropped.
encoded(Query, Lexical, Items, Encode) ->
    %% a candidate is identified by {url, pos}: pos alone collides between
    %% item candidates and Wikipedia sentences
    Scored = sets:from_list([{U, P} || #{cand := #{url := U, pos := P}} <- Lexical]),
    Wiki = [I#{score => 0.0} || I = #{cand := #{source := ?WIKI, url := U, pos := P}} <- Items,
                                not sets:is_element({U, P}, Scored)],
    Pool = lists:sublist(sort(Lexical ++ Wiki), ?MAX_ENCODED),
    case Pool of
        [] -> {ok, []};
        _ ->
            Texts = [maps:get(text, C) || #{cand := C} <- Pool],
            case catch Encode([Query | Texts]) of
                {ok, [QVec | Vecs]} when length(Vecs) =:= length(Pool) ->
                    {ok, [I#{score => em_vec:cosine(QVec, V), vec => V}
                          || {I, V} <- lists:zip(Pool, Vecs),
                             em_vec:cosine(QVec, V) >= ?MIN_SIM]};
                _ -> error
            end
    end.

%% Real sentences first, then by score, then by order of appearance.
sort(Items) ->
    lists:sort(fun(#{cand := #{title_only := TA, pos := PA}, score := SA},
                   #{cand := #{title_only := TB, pos := PB}, score := SB}) ->
                   {TA, -SA, PA} =< {TB, -SB, PB}
               end, Items).

walk(Items, Budget, PerPage, Dup) -> walk(Items, Budget, PerPage, Dup, #{}, [], []).

walk([], _Left, _PerPage, _Dup, _Pages, _Seen, Acc) -> lists:reverse(Acc);
walk([I = #{cand := C = #{text := Text, url := Url}} | Rest], Left, PerPage, Dup, Pages, Seen, Acc) ->
    N = maps:get(Url, Pages, 0),
    %% the per-page cap does not apply to the Wikipedia lead, but its
    %% sentences count towards the page
    Capped = N >= PerPage andalso not maps:is_key(lead, I),
    case Capped orelse duplicate(I, Seen, Dup) of
        true -> walk(Rest, Left, PerPage, Dup, Pages, Seen, Acc);
        false ->
            Cost = cost(Text),
            if
                Cost =< Left ->
                    walk(Rest, Left - Cost, PerPage, Dup, Pages#{Url => N + 1}, [I | Seen], [C | Acc]);
                Acc =:= [] ->
                    %% the first entry is cut to the budget rather than lost
                    Cut = cut(Text, Left),
                    lists:reverse([C#{text := Cut}]);
                true ->
                    lists:reverse(Acc)
            end
    end.

duplicate(I, Seen, Dup) ->
    lists:any(fun(Other) -> near(I, Other, Dup) end, Seen).

%% Lead sentences carry no vector: they are compared lexically.
near(#{vec := V}, #{vec := W}, cosine) -> em_vec:cosine(V, W) >= ?COSINE_DUP;
near(#{ws := A}, #{ws := B}, _) -> jaccard(A, B) >= ?JACCARD_DUP.

jaccard([], []) -> 1.0;
jaccard(A, B) ->
    Inter = length([W || W <- A, lists:member(W, B)]),
    Union = length(A) + length(B) - Inter,
    Inter / Union.

cost(Text) -> ceil(byte_size(Text) / 3.5).

%% Text cut at a word boundary, ending with an ellipsis, that costs at
%% most Budget tokens.
cut(Text, Budget) ->
    Ellipsis = <<"…"/utf8>>,
    MaxBytes = trunc(Budget * 3.5) - byte_size(Ellipsis),
    case MaxBytes =< 0 of
        true -> <<>>;
        false ->
            Prefix = prefix_bytes(Text, MaxBytes),
            Words = case binary:matches(Prefix, <<" ">>) of
                        [] -> Prefix;
                        Ms -> {Pos, _} = lists:last(Ms),
                              %% when the cut falls on a word end, keep it whole
                              case byte_size(Prefix) < byte_size(Text) andalso
                                   binary:at(Text, byte_size(Prefix)) =:= $\s of
                                  true -> Prefix;
                                  false -> binary:part(Prefix, 0, Pos)
                              end
                    end,
            <<(string:trim(Words, trailing))/binary, Ellipsis/binary>>
    end.

%% The longest prefix of Text of at most Max bytes, never inside a
%% UTF-8 character.
prefix_bytes(Text, Max) -> prefix_bytes(Text, Max, <<>>).
prefix_bytes(<<C/utf8, Rest/binary>>, Max, Acc) ->
    Char = <<C/utf8>>,
    case byte_size(Acc) + byte_size(Char) =< Max of
        true -> prefix_bytes(Rest, Max, <<Acc/binary, Char/binary>>);
        false -> Acc
    end;
prefix_bytes(_, _, Acc) -> Acc.

%% n = rank of the entry's URL by first appearance in the kept list.
number(Cands) ->
    {Entries, _} =
        lists:mapfoldl(fun(#{text := T, url := U, title := Ti, source := S}, Ranks) ->
                           Ranks1 = case Ranks of
                                        #{U := _} -> Ranks;
                                        _ -> Ranks#{U => map_size(Ranks) + 1}
                                    end,
                           {#{n => maps:get(U, Ranks1), text => T, url => U, title => Ti, source => S}, Ranks1}
                       end, #{}, Cands),
    Entries.

%% @doc Evidence entries for Query: the result Items' sentences plus the
%% Wikipedia candidates awaited until Deadline. `[]' when disabled.
-spec build(binary(), [map()], emquest_wiki:handle() | disabled | {done, [cand()]}, integer()) -> [entry()].
build(Query, Items, WikiRef, Deadline) ->
    case emconf:get_bool("evidence", "enabled", true) of
        false -> [];
        true ->
            Cands = candidates_from_items(Items) ++ emquest_wiki:await(WikiRef, Deadline),
            Mode = case emquest_encoder:enabled() of
                       true  -> {encoder, fun(Ts) -> emquest_encoder:embed_many(Ts, emconf:get_int("evidence", "encoder_timeout_ms", 6000)) end};
                       false -> lexical
                   end,
            select(Query, Cands, (opts())#{mode => Mode})
    end.

%% @doc Selection options from `[evidence]'.
-spec opts() -> map().
opts() ->
    #{budget => emconf:get_int("evidence", "budget_tokens", 450),
      per_page => emconf:get_int("evidence", "per_page", 3)}.

%% @doc Entries with binary keys, ready for JSON encoding.
-spec to_json([entry()]) -> [map()].
to_json(Entries) ->
    [#{<<"n">> => N, <<"text">> => T, <<"url">> => U, <<"title">> => Ti, <<"source">> => S}
     || #{n := N, text := T, url := U, title := Ti, source := S} <- Entries].
