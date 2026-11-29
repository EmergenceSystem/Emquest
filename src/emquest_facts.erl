%%%-------------------------------------------------------------------
%%% @doc emquest_facts - spec-sheet cards for questions naming a thing
%%% ("f40", "fiche technique du Rafale", "c'est quoi la tour Eiffel ?").
%%%
%%% A thing is better told by its sheet (maker, dates, figures) than by
%%% quoted sentences. The sheet is built from two sources and every value is
%%% cited: the infobox of the French Wikipedia article whose title names the
%%% subject (sections and rows, [1]) and the Wikidata item of that article
%%% (items, quantities and dates, [2]). A Wikidata fact joins the infobox row
%%% with the same label: the same value gains the second source, a different
%%% one is shown beside it (the two sources disagree at times: the F40's
%%% length is 4 430 mm in one, 4 358 mm in the other); the others form a
%%% section of their own. Official keyless APIs only; nothing generated.
%%%
%%% Port of kobold's `kobold_facts'. Called from `emquest_guide' as its third
%%% kind of card.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_facts).

-export([wanted/1, topic/1, find/2, pick_title/2, parse_infobox/1, parse_wikidata/1,
         ids/1, parse_labels/1, value_text/2, merge/2, to_card/1]).

-define(WIKI_API, "https://fr.wikipedia.org/w/api.php").
-define(WIKIDATA_API, "https://www.wikidata.org/w/api.php").
%% The search gives up this long (ms) before the caller's deadline.
-define(RESERVE, 150).
%% Words that frame a question without naming its subject (normalised).
-define(FRAMING, [<<"fiche">>, <<"fiches">>, <<"technique">>, <<"techniques">>,
                  <<"caracteristique">>, <<"caracteristiques">>, <<"specs">>, <<"spec">>,
                  <<"specifications">>, <<"infos">>, <<"info">>, <<"informations">>,
                  <<"donnees">>, <<"histoire">>]).
%% Subject words at most: a longer question asks something, not for a thing.
-define(MAX_TOPIC, 4).
%% An infobox with fewer rows makes no sheet.
-define(MIN_ROWS, 3).
%% Wikidata properties that tell nothing on a sheet (instance of, subclass of,
%% categories, templates, ...).
-define(SKIP_PROPS, [<<"P31">>, <<"P279">>, <<"P910">>, <<"P1424">>, <<"P5008">>, <<"P1343">>,
                     <<"P373">>, <<"P7867">>, <<"P8989">>,
                     %% names: the sheet is titled already
                     <<"P1448">>, <<"P1476">>, <<"P1559">>, <<"P1705">>, <<"P2561">>, <<"P1813">>]).
-define(KEEP_TYPES, [<<"wikibase-item">>, <<"quantity">>, <<"time">>, <<"monolingualtext">>]).
-define(MAX_VALUES, 3).
%% A value is at most this many characters.
-define(VALUE_CHARS, 200).
%% A card has at most this many rows.
-define(MAX_ROWS, 40).
-define(OTHERS, <<"Autres données"/utf8>>).

-type value() :: #{text := binary(), sources := [pos_integer()]}.
-type row() :: #{label := binary(), values := [value()]}.
-type section() :: #{name := binary(), rows := [row()]}.
-type source() :: #{n := pos_integer(), name := binary(), url := binary()}.
-type sheet() :: #{title := binary(), url := binary(), sources := [source()],
                   sections := [section()]}.
-export_type([sheet/0]).

%%--------------------------------------------------------------------
%% Which questions
%%--------------------------------------------------------------------

%% @doc A question naming a thing: not a recipe or tutorial question, not an
%% explanation ("pourquoi ...", "comment ...") or a follow-up ("et ...",
%% "mais ..."), and with 1 to 4 subject words.
-spec wanted(binary()) -> boolean().
wanted(Question) ->
    N = norm(Question),
    emquest_guide:base_kind(Question) =:= none
        andalso re:run(N, "^\\s*(?:et|mais|pourquoi|comment)\\b", [unicode]) =:= nomatch
        andalso begin
                    L = length(topic(Question)),
                    L >= 1 andalso L =< ?MAX_TOPIC
                end.

%% @doc The subject words of a question, lowercased, without its frame.
-spec topic(binary()) -> [binary()].
topic(Question) ->
    [W || W <- content_words(Question), not lists:member(norm(W), ?FRAMING)].

%% The words of Q that are not stopwords, lowercased.
content_words(Q) ->
    Lower = binary:replace(string:lowercase(Q), <<"’"/utf8>>, <<"'">>, [global]),
    Words = [unelide(W) || W <- re:split(Lower, "[^\\p{L}\\p{N}'-]+", [unicode, {return, binary}, trim])],
    Stop = stopwords(),
    [W || W <- Words, W =/= <<>>, not lists:member(W, Stop)].

%% "l'arc" -> "arc": a leading elided particle is no part of the word.
unelide(W) ->
    re:replace(W, "^(?:l|d|j|m|n|s|t|c|qu|jusqu|lorsqu|puisqu)'(?=.)", "",
               [unicode, {return, binary}]).

stopwords() ->
    [unicode:characters_to_binary(W) || W <- string:lexemes(
        "qui que quoi quel quelle quels quelles comment pourquoi quand où combien "
        "est sont était a ont ai as avait sera c ce cet cette ces ça d de du des "
        "le la les l un une et ou en au aux à dans sur pour par avec il elle ils "
        "elles on je tu nous vous y s se sa son ses leur leurs me m t n ne pas "
        "aujourd hui aujourd'hui hier demain maintenant actuellement dernier "
        "dernière récemment gagné gagne fait faire dit what who when where why how "
        "is are was the a an of in on to did does "
        "c'est qu'est-ce est-ce prochain prochaine prochains prochaines "
        "tiens sinon dis moi exactement vraiment alors donc aussi encore", " ")].

%%--------------------------------------------------------------------
%% Finding one
%%--------------------------------------------------------------------

%% @doc The sheet card for a question naming a thing, `none' otherwise. Fetch
%% (Url -> {ok, Body} | error) is injected; Deadline is an absolute
%% erlang:monotonic_time(millisecond) value. Runs in the caller's process
%% (the guide worker, killed at its deadline).
-spec find(binary(), #{fetch := fun((binary()) -> {ok, binary()} | error),
                       deadline := integer()}) -> {ok, #{binary() => term()}} | none.
find(Question, #{fetch := Fetch0, deadline := Deadline}) ->
    Stop = Deadline - ?RESERVE,
    Fetch = fun(Url) ->
                case erlang:monotonic_time(millisecond) >= Stop of
                    true -> error;
                    false -> Fetch0(Url)
                end
            end,
    try find_here(Question, Fetch) of
        {ok, Sheet} -> {ok, to_card(Sheet)};
        none -> none
    catch _:_ -> none
    end.

find_here(Question, Fetch) ->
    Topic = topic(Question),
    Api = wiki_api(),
    Search = <<Api/binary, "?action=query&list=search&srlimit=5&format=json&formatversion=2&srsearch=",
               (quote(lists:join(<<" ">>, Topic)))/binary>>,
    maybe
        {ok, SearchJson} ?= Fetch(Search),
        {ok, Title} ?= pick_title(SearchJson, Topic),
        {ok, PageJson} ?= Fetch(<<Api/binary, "?action=parse&redirects=1&prop=text%7Cproperties"
                                  "&section=0&format=json&formatversion=2&page=",
                                  (quote(Title))/binary>>),
        {ok, #{<<"parse">> := Parse}} ?= decode(PageJson),
        Box = parse_infobox(text_of(Parse)),
        Sections = case rows(Box) >= ?MIN_ROWS of
                       true -> Box;
                       false -> []
                   end,
        PageTitle = case maps:get(<<"title">>, Parse, Title) of
                        PT when is_binary(PT) -> PT;
                        _ -> Title
                    end,
        Url = page_url(PageTitle),
        {Wd, WdSources} = case wikidata(Parse, Fetch) of
                              {ok, Qid, Facts} ->
                                  {Facts, [#{n => 2, name => <<"Wikidata">>,
                                             url => <<"https://www.wikidata.org/wiki/", Qid/binary>>}]};
                              none -> {[], []}
                          end,
        %% Without an infobox, the sheet is Wikidata's alone (cited alone).
        {Merged, Sources} = case Sections of
                                [] -> {[S#{name := <<>>, rows := [first_source(R) || R <- Rs]}
                                         || S = #{rows := Rs} <- merge([], Wd)],
                                       [Src#{n := 1} || Src <- WdSources]};
                                _ -> {merge(Sections, Wd),
                                      [#{n => 1, name => <<"Wikipédia"/utf8>>, url => Url} | WdSources]}
                            end,
        true ?= rows(Merged) >= ?MIN_ROWS,
        {ok, #{title => PageTitle, url => Url, sources => Sources, sections => Merged}}
    else
        _ -> none
    end.

text_of(Parse) ->
    case maps:get(<<"text">>, Parse, <<>>) of
        T when is_binary(T) -> T;
        _ -> <<>>
    end.

rows(Sections) -> length(lists:append([Rs || #{rows := Rs} <- Sections])).

%% Wikidata alone is source 1.
first_source(R = #{values := Vs}) -> R#{values := [V#{sources := [1]} || V <- Vs]}.

%% {ok, Qid, [{Label, [Text]}]}: the item's facts, labelled in French (else
%% English), facts without a label left out.
wikidata(Parse, Fetch) ->
    %% a malformed value drops the Wikidata half, never the infobox
    try wikidata_facts(Parse, Fetch)
    catch _:_ -> none
    end.

wikidata_facts(Parse, Fetch) ->
    Api = wikidata_api(),
    maybe
        #{<<"properties">> := #{<<"wikibase_item">> := Qid}} ?= Parse,
        true ?= is_binary(Qid) andalso re:run(Qid, "^Q[0-9]+\\z") =/= nomatch,
        {ok, ClaimsJson} ?= Fetch(<<Api/binary, "?action=wbgetentities&props=claims&format=json&ids=",
                                    Qid/binary>>),
        Claims = parse_wikidata(ClaimsJson),
        Ids = iolist_to_binary(lists:join(<<"%7C">>, lists:sublist(ids(Claims), 50))),
        {ok, LabelsJson} ?= Fetch(<<Api/binary, "?action=wbgetentities&props=labels"
                                    "&languages=fr%7Cen&format=json&ids=", Ids/binary>>),
        Labels = parse_labels(LabelsJson),
        Facts = [{L, Texts} || {P, Vs} <- Claims,
                               L <- [maps:get(P, Labels, undefined)], L =/= undefined,
                               Texts <- [[T || V <- Vs, T <- [value_text(V, Labels)], T =/= undefined]],
                               Texts =/= []],
        {ok, Qid, Facts}
    else
        _ -> none
    end.

wiki_api() ->
    unicode:characters_to_binary(application:get_env(emquest, facts_wiki_api_url, ?WIKI_API)).

wikidata_api() ->
    unicode:characters_to_binary(application:get_env(emquest, facts_wikidata_api_url, ?WIKIDATA_API)).

page_url(Title) ->
    T = binary:replace(Title, <<" ">>, <<"_">>, [global]),
    <<"https://fr.wikipedia.org/wiki/", (uri_string:quote(T, "_()',"))/binary>>.

quote(Words) -> uri_string:quote(iolist_to_binary(Words)).

decode(Bin) ->
    try thoas:decode(Bin) of
        {ok, Json} -> {ok, Json};
        _ -> error
    catch _:_ -> error
    end.

%% @doc The first search result whose title names every subject word (by its
%% first 4 letters, accents ignored).
-spec pick_title(binary(), [binary()]) -> {ok, binary()} | none.
pick_title(Json, Topic) ->
    Titles = case decode(Json) of
                 {ok, #{<<"query">> := #{<<"search">> := Rs}}} when is_list(Rs) ->
                     [T || #{<<"title">> := T} <- Rs, is_binary(T)];
                 _ -> []
             end,
    Stems = [stem(W) || W <- Topic],
    case [T || T <- Titles, Stems =/= [], names_all(Stems, T)] of
        [T | _] -> {ok, T};
        [] -> none
    end.

names_all(Stems, Title) ->
    Words = words(Title),
    lists:all(fun(S) -> lists:any(fun(W) -> string:prefix(W, S) =/= nomatch end, Words) end, Stems).

%%--------------------------------------------------------------------
%% The infobox
%%--------------------------------------------------------------------

%% @doc The sections of the article's infobox: header rows open a section,
%% label and value rows fill it (references, images and empty rows left out).
%% Two layouts are read: the older `<table class="infobox">' with header rows,
%% and the current `<div class="infobox">' of one captioned `<table>' per
%% section.
-spec parse_infobox(binary()) -> [#{name := binary(), rows := [{binary(), binary()}]}].
parse_infobox(Html) ->
    case re:run(Html, "<table[^>]*class=\"[^\"]*infobox[^\"]*\"[^>]*>(.*?)</table>",
                [dotall, caseless, {capture, all_but_first, binary}]) of
        {match, [Box]} -> sections(Box, <<>>);
        nomatch ->
            case div_box(Html) of
                {ok, Box} ->
                    case re:run(Box, "<table[^>]*>(.*?)</table>",
                                [global, dotall, caseless, {capture, all_but_first, binary}]) of
                        {match, Ms} -> lists:append([table_sections(T) || [T] <- Ms]);
                        nomatch -> []
                    end;
                none -> []
            end
    end.

%% A captioned table: its caption names its first section.
table_sections(T) ->
    Name = case re:run(T, "<caption[^>]*>(.*?)</caption>",
                       [dotall, caseless, {capture, all_but_first, binary}]) of
               {match, [C]} -> cell(C);
               nomatch -> <<>>
           end,
    sections(T, Name).

sections(Box, Name) ->
    Rows = case re:run(Box, "<tr[^>]*>(.*?)</tr>",
                       [global, dotall, caseless, {capture, all_but_first, binary}]) of
               {match, Ms} -> [R || [R] <- Ms];
               nomatch -> []
           end,
    {Last, Done} = lists:foldl(fun infobox_row/2, {#{name => Name, rows => []}, []}, Rows),
    [S#{rows := lists:reverse(Rs)} || S = #{rows := Rs} <- lists:reverse([Last | Done]),
                                       Rs =/= []].

%% The first `<div class="...infobox...">' with everything up to its closing
%% tag (divs counted).
div_box(Html) ->
    case re:run(Html, "<div[^>]*class=\"[^\"]*infobox[^\"]*\"[^>]*>",
                [caseless, {capture, first, index}]) of
        {match, [{Start, _}]} ->
            Rest = binary:part(Html, Start, byte_size(Html) - Start),
            case re:run(Rest, "<div[\\s>]|</div\\s*>", [global, caseless, {capture, first, index}]) of
                {match, Ts} -> div_end(Ts, 0, Rest);
                nomatch -> none
            end;
        nomatch -> none
    end.

div_end([], _Depth, _Rest) -> none;
div_end([[{Pos, Len}] | Ts], Depth, Rest) ->
    D = case binary:at(Rest, Pos + 1) of
            $/ -> Depth - 1;
            _ -> Depth + 1
        end,
    case D =< 0 of
        true -> {ok, binary:part(Rest, 0, Pos + Len)};
        false -> div_end(Ts, D, Rest)
    end.

infobox_row(Tr, {Cur = #{rows := Rs}, Done}) ->
    Th = re:run(Tr, "<th[^>]*>(.*?)</th>", [dotall, caseless, {capture, all_but_first, binary}]),
    Td = re:run(Tr, "<td[^>]*>(.*?)</td>", [dotall, caseless, {capture, all_but_first, binary}]),
    case {Th, Td} of
        {{match, [L]}, {match, [V]}} ->
            case {cell(L), cell(V)} of
                {<<>>, _} -> {Cur, Done};
                {_, <<>>} -> {Cur, Done};
                {Label, Value} -> {Cur#{rows := [{Label, Value} | Rs]}, Done}
            end;
        {{match, [H]}, nomatch} ->
            case cell(H) of
                <<>> -> {Cur, Done};
                Name -> {#{name => Name, rows => []}, [Cur | Done]}
            end;
        _ -> {Cur, Done}
    end.

%% A cell's text: references and styles out, tags out, entities decoded,
%% spaces collapsed (no-break spaces too), no space before punctuation.
cell(B) ->
    NoRefs = re:replace(B, "<sup[^>]*class=\"[^\"]*reference[^\"]*\"[^>]*>.*?</sup>"
                           "|<style[^>]*>.*?</style>", "",
                        [global, dotall, caseless, {return, binary}]),
    %% cm<sup>3</sup> is cm³, not cm 3
    Powers = lists:foldl(fun({D, P}, Acc) ->
                                 re:replace(Acc, "<sup[^>]*>\\s*" ++ D ++ "\\s*</sup>", P,
                                            [global, caseless, unicode, {return, binary}])
                         end, NoRefs, [{"2", "²"}, {"3", "³"}]),
    T = emquest_guide:clean(Powers),
    T1 = re:replace(T, "[\\x{00A0}\\x{2000}-\\x{200A}\\x{202F}\\x{205F}\\x{3000}]", " ", [global, unicode, {return, binary}]),
    T2 = re:replace(T1, "\\s+([,.;:)])", "\\1", [global, unicode, {return, binary}]),
    T3 = re:replace(T2, "\\(\\s+", "(", [global, unicode, {return, binary}]),
    cut(string:trim(re:replace(T3, "\\s+", " ", [global, unicode, {return, binary}]))).

%%--------------------------------------------------------------------
%% Wikidata
%%--------------------------------------------------------------------

%% @doc [{Property, [Value]}] of an item's claims, by property number: items,
%% quantities, dates and texts (at most 3 each), deprecated ones and
%% identifiers left out.
-spec parse_wikidata(binary()) -> [{binary(), [term()]}].
parse_wikidata(Json) ->
    Claims = case decode(Json) of
                 {ok, #{<<"entities">> := Es}} when is_map(Es) ->
                     case maps:values(Es) of
                         [#{<<"claims">> := C} | _] when is_map(C) -> C;
                         _ -> #{}
                     end;
                 _ -> #{}
             end,
    Props = [{P, Vs} || {P, Cs} <- maps:to_list(Claims), is_list(Cs),
                        not lists:member(P, ?SKIP_PROPS),
                        Vs <- [lists:sublist([V || C <- Cs, V <- claim(C)], ?MAX_VALUES)],
                        Vs =/= []],
    lists:sort(fun({A, _}, {B, _}) -> pnum(A) =< pnum(B) end, Props).

pnum(<<"P", N/binary>>) -> try binary_to_integer(N) catch _:_ -> 0 end;
pnum(_) -> 0.

claim(#{<<"rank">> := <<"deprecated">>}) -> [];
claim(#{<<"mainsnak">> := #{<<"datatype">> := Type, <<"datavalue">> := #{<<"value">> := V}}}) ->
    case lists:member(Type, ?KEEP_TYPES) of
        false -> [];
        true -> claim_value(Type, V)
    end;
claim(_) -> [].

claim_value(<<"wikibase-item">>, #{<<"id">> := Id}) -> [{item, Id}];
claim_value(<<"quantity">>, #{<<"amount">> := A} = V) ->
    Unit = case maps:get(<<"unit">>, V, <<"1">>) of
               <<"1">> -> none;
               U -> lists:last(binary:split(U, <<"/">>, [global]))
           end,
    [{quantity, A, Unit}];
claim_value(<<"time">>, #{<<"time">> := T, <<"precision">> := P}) -> [{time, T, P}];
claim_value(<<"monolingualtext">>, #{<<"text">> := T}) -> [{text, T}];
claim_value(_, _) -> [].

%% @doc The ids to label: properties, items, units.
-spec ids([{binary(), [term()]}]) -> [binary()].
ids(Claims) ->
    dedup(lists:append([[P | [Id || V <- Vs, Id <- case V of
                                                      {item, I} -> [I];
                                                      {quantity, _, U} when U =/= none -> [U];
                                                      _ -> []
                                                  end]]
                        || {P, Vs} <- Claims])).

dedup(L) -> dedup(L, []).
dedup([], Acc) -> lists:reverse(Acc);
dedup([X | Rest], Acc) ->
    case lists:member(X, Acc) of
        true -> dedup(Rest, Acc);
        false -> dedup(Rest, [X | Acc])
    end.

%% @doc Id => label, in French else English; ids without either left out.
-spec parse_labels(binary()) -> #{binary() => binary()}.
parse_labels(Json) ->
    Es = case decode(Json) of
             {ok, #{<<"entities">> := E}} when is_map(E) -> E;
             _ -> #{}
         end,
    maps:from_list([{Id, L} || {Id, E} <- maps:to_list(Es), is_map(E),
                               L <- [entity_label(maps:get(<<"labels">>, E, #{}))],
                               L =/= undefined]).

entity_label(#{<<"fr">> := #{<<"value">> := V}}) -> V;
entity_label(#{<<"en">> := #{<<"value">> := V}}) -> V;
entity_label(_) -> undefined.

%% @doc A Wikidata value as French text; undefined for an item without a label.
-spec value_text(term(), #{binary() => binary()}) -> binary() | undefined.
value_text({item, Id}, Labels) -> maps:get(Id, Labels, undefined);
value_text({text, T}, _) -> T;
value_text({quantity, Amount, Unit}, Labels) ->
    N = number(Amount),
    case Unit of
        none -> N;
        _ ->
            case maps:get(Unit, Labels, undefined) of
                undefined -> N;
                L -> <<N/binary, " ", (unit(L))/binary>>
            end
    end;
value_text({time, T, P}, _) ->
    case re:run(T, "^([+-])0*(\\d+)-(\\d\\d)-(\\d\\d)", [{capture, all_but_first, binary}]) of
        {match, [Sign, Y, M, D]} ->
            Year = case Sign of
                       <<"-">> -> <<Y/binary, " av. J.-C.">>;
                       _ -> Y
                   end,
            if P >= 11 -> <<D/binary, "/", M/binary, "/", Year/binary>>;
               P =:= 10 -> <<M/binary, "/", Year/binary>>;
               true -> Year
            end;
        nomatch -> undefined
    end;
value_text(_, _) -> undefined.

%% "+4358" -> "4 358", "+0.34" -> "0,34".
number(Amount) ->
    A = string:trim(Amount, leading, "+"),
    {Int, Frac} = case binary:split(A, <<".">>) of
                      [I, F] -> {I, F};
                      [I] -> {I, <<>>}
                  end,
    {Sign, Digits} = case Int of
                         <<"-", D/binary>> -> {<<"-">>, D};
                         D -> {<<>>, D}
                     end,
    Grouped = group(Digits),
    case Frac of
        <<>> -> <<Sign/binary, Grouped/binary>>;
        _ -> <<Sign/binary, Grouped/binary, ",", Frac/binary>>
    end.

group(D) when byte_size(D) =< 3 -> D;
group(D) ->
    {H, T} = split_binary(D, byte_size(D) - 3),
    <<(group(H))/binary, " ", T/binary>>.

unit(L) ->
    case norm(L) of
        <<"millimetre">> -> <<"mm">>;
        <<"centimetre">> -> <<"cm">>;
        <<"metre">> -> <<"m">>;
        <<"kilometre">> -> <<"km">>;
        <<"kilogramme">> -> <<"kg">>;
        <<"gramme">> -> <<"g">>;
        <<"tonne">> -> <<"t">>;
        <<"kilometre par heure">> -> <<"km/h">>;
        <<"cheval-vapeur">> -> <<"ch">>;
        <<"kilowatt">> -> <<"kW">>;
        <<"litre">> -> <<"L">>;
        <<"seconde">> -> <<"s">>;
        <<"newton metre">> -> <<"N m">>;
        <<"centimetre cube">> -> <<"cm³"/utf8>>;
        _ -> L
    end.

%%--------------------------------------------------------------------
%% Aggregation
%%--------------------------------------------------------------------

%% @doc The infobox rows ([1]) with the Wikidata facts ([2]) joined: a fact
%% goes to the first row with its label (or a label starting with it, "masse"
%% for "Masse à vide"); the same value (same digits, or same text) gains [2],
%% a different one is added beside it; the facts no row takes form "Autres
%% données".
-spec merge([#{name := binary(), rows := [{binary(), binary()}]}], [{binary(), [binary()]}]) ->
    [section()].
merge(Sections, Wd) ->
    Base = [S#{rows := [#{label => L, values => [#{text => V, sources => [1]}]} || {L, V} <- Rs]}
            || S = #{rows := Rs} <- Sections],
    {Merged, Others} =
        lists:foldl(fun({L, Texts}, {Ss, Os}) ->
                            Text = iolist_to_binary(lists:join(<<", ">>, Texts)),
                            case join_row(Ss, L, Text) of
                                {ok, Ss1} -> {Ss1, Os};
                                none ->
                                    %% the same words under another label
                                    %% ("fabricant: Ferrari" for "Marque")
                                    case digits(Text) =:= <<>> andalso confirm(Ss, Text) of
                                        {ok, Ss2} -> {Ss2, Os};
                                        _ -> {Ss, [#{label => capital(L),
                                                     values => [#{text => Text, sources => [2]}]} | Os]}
                                    end
                            end
                    end, {Base, []}, Wd),
    case Others of
        [] -> Merged;
        _ -> Merged ++ [#{name => ?OTHERS, rows => lists:reverse(Others)}]
    end.

join_row(Sections, Label, Text) ->
    Key = norm(Label),
    {Out, Found} =
        lists:mapfoldl(
          fun(S = #{rows := Rows}, false) ->
                  {Rows1, F} = lists:mapfoldl(
                                 fun(R = #{label := RL, values := Vs}, false) ->
                                         case same_label(norm(RL), Key) of
                                             true -> {R#{values := add(Vs, Text)}, true};
                                             false -> {R, false}
                                         end;
                                    (R, true) -> {R, true}
                                 end, false, Rows),
                  {S#{rows := Rows1}, F};
             (S, true) -> {S, true}
          end, false, Sections),
    case Found of
        true -> {ok, Out};
        false -> none
    end.

%% Adds [2] to the first value with the same text, under any label.
confirm(Sections, Text) ->
    {Out, Found} =
        lists:mapfoldl(
          fun(S = #{rows := Rows}, false) ->
                  {Rows1, F} = lists:mapfoldl(
                                 fun(R = #{values := Vs}, false) ->
                                         case lists:any(fun(#{text := T}) -> same_value(T, Text) end, Vs) of
                                             true -> {R#{values := add(Vs, Text)}, true};
                                             false -> {R, false}
                                         end;
                                    (R, true) -> {R, true}
                                 end, false, Rows),
                  {S#{rows := Rows1}, F};
             (S, true) -> {S, true}
          end, false, Sections),
    case Found of
        true -> {ok, Out};
        false -> none
    end.

same_label(A, B) ->
    A =:= B orelse string:prefix(A, <<B/binary, " ">>) =/= nomatch
        orelse string:prefix(B, <<A/binary, " ">>) =/= nomatch.

add(Values, Text) ->
    case lists:splitwith(fun(#{text := T}) -> not same_value(T, Text) end, Values) of
        {Before, [V = #{sources := Ss} | After]} ->
            Before ++ [V#{sources := lists:usort([2 | Ss])} | After];
        {_, []} -> Values ++ [#{text => Text, sources => [2]}]
    end.

same_value(A, B) ->
    case {digits(A), digits(B)} of
        {<<>>, <<>>} -> norm(A) =:= norm(B);
        {DA, DB} -> DA =:= DB
    end.

digits(B) -> << <<C>> || <<C>> <= B, C >= $0, C =< $9 >>.

capital(<<>>) -> <<>>;
capital(L) ->
    [First | Rest] = string:next_grapheme(L),
    unicode:characters_to_binary([string:uppercase([First]), Rest]).

%%--------------------------------------------------------------------
%% The card
%%--------------------------------------------------------------------

%% @doc The sheet as a card (binary keys, empty section names omitted): at
%% most 40 rows (the tail goes first, "Autres données" before the rest) and
%% values of at most 200 characters.
-spec to_card(sheet()) -> #{binary() => term()}.
to_card(#{title := Title, url := Url, sources := Sources, sections := Sections}) ->
    Kept = limit(Sections, ?MAX_ROWS),
    #{<<"kind">> => <<"facts">>, <<"name">> => Title, <<"url">> => Url,
      <<"sources">> => [#{<<"n">> => N, <<"name">> => Nm, <<"url">> => U}
                        || #{n := N, name := Nm, url := U} <- Sources],
      <<"sections">> => [section_card(S) || S <- Kept]}.

section_card(#{name := Name, rows := Rows}) ->
    Base = #{<<"rows">> => [#{<<"label">> => L,
                              <<"values">> => [#{<<"text">> => cut(T), <<"sources">> => Ns}
                                               || #{text := T, sources := Ns} <- Vs]}
                            || #{label := L, values := Vs} <- Rows]},
    case Name of
        <<>> -> Base;
        _ -> Base#{<<"name">> => Name}
    end.

%% The first Max rows, sections left empty dropped.
limit(Sections, Max) ->
    {Out, _} = lists:mapfoldl(
                 fun(S = #{rows := Rows}, Left) ->
                         Taken = lists:sublist(Rows, Left),
                         {S#{rows := Taken}, Left - length(Taken)}
                 end, Max, Sections),
    [S || S = #{rows := Rs} <- Out, Rs =/= []].

%%--------------------------------------------------------------------
%% Helpers
%%--------------------------------------------------------------------

cut(T) ->
    case string:length(T) =< ?VALUE_CHARS of
        true -> T;
        false ->
            Head = unicode:characters_to_binary(string:slice(T, 0, ?VALUE_CHARS - 1)),
            Words = case re:run(Head, "^(.*\\S)\\s+\\S*$", [unicode, {capture, [1], binary}]) of
                        {match, [W]} -> W;
                        nomatch -> Head
                    end,
            <<Words/binary, "…"/utf8>>
    end.

stem(W) -> string:slice(norm(W), 0, 4).

words(B) ->
    [norm(W) || W <- re:split(B, "[^\\p{L}\\p{N}]+", [unicode, ucp, {return, binary}]), W =/= <<>>].

%% Lowercase, accents stripped, ligatures split (oe, ae).
norm(B) ->
    L = string:lowercase(B),
    L1 = binary:replace(binary:replace(L, <<"œ"/utf8>>, <<"oe">>, [global]),
                        <<"æ"/utf8>>, <<"ae">>, [global]),
    Nfd = unicode:characters_to_nfd_binary(L1),
    re:replace(Nfd, "\\p{Mn}+", "", [global, unicode, {return, binary}]).
