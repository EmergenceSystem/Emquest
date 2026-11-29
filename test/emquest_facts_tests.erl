-module(emquest_facts_tests).
-include_lib("eunit/include/eunit.hrl").

now_ms() -> erlang:monotonic_time(millisecond).

%% --- which questions --------------------------------------------------------

wanted_test() ->
    [?assert(emquest_facts:wanted(Q))
     || Q <- [<<"f40">>, <<"Ferrari F40">>, <<"fiche technique de la F40">>,
              <<"c'est quoi la tour Eiffel ?">>, <<"caractéristiques du Rafale"/utf8>>,
              <<"viaduc de millau">>, <<"c'est quoi un ornithorynque">>]],
    [?assertNot(emquest_facts:wanted(Q))
     || Q <- [<<"recette tarte aux fraises">>, <<"comment monter un PC">>,
              <<"et la cuisson, c'est combien de temps ?">>, <<"qui a gagné ?"/utf8>>,
              <<"mais la hauteur ?">>, <<"pourquoi le ciel est bleu">>,
              <<"comment fonctionne un moteur">>,
              <<"pourquoi le ciel est bleu la nuit quand il fait froid en hiver ?">>,
              <<"">>, <<"le la les">>]].

topic_test() ->
    ?assertEqual([<<"f40">>], emquest_facts:topic(<<"fiche technique de la F40">>)),
    ?assertEqual([<<"tour">>, <<"eiffel">>], emquest_facts:topic(<<"c'est quoi la tour Eiffel ?">>)).

%% --- Wikipedia --------------------------------------------------------------

%% The first result whose title names every subject word.
pick_title_test() ->
    Json = <<"{\"query\":{\"search\":[{\"title\":\"F50\"},{\"title\":\"Ferrari F40\"},"
             "{\"title\":\"F40\"}]}}">>,
    ?assertEqual({ok, <<"Ferrari F40">>}, emquest_facts:pick_title(Json, [<<"f40">>])),
    ?assertEqual(none, emquest_facts:pick_title(Json, [<<"porsche">>])),
    ?assertEqual(none, emquest_facts:pick_title(<<"{}">>, [<<"f40">>])),
    ?assertEqual(none, emquest_facts:pick_title(<<"not json">>, [<<"f40">>])),
    ?assertEqual(none, emquest_facts:pick_title(Json, [])).

-define(INFOBOX, <<"<div><table class=\"infobox_v3 infobox\"><tbody>"
                   "<tr><td colspan=\"2\"><img src=\"x.jpg\"></td></tr>"
                   "<tr><th scope=\"row\">Marque</th><td><a href=\"/wiki/Ferrari\">Ferrari</a></td></tr>"
                   "<tr><th scope=\"row\">Ann&eacute;es de production</th><td>1987 - 1992</td></tr>"
                   "<tr><th colspan=\"2\" class=\"entete\">Masse et performances</th></tr>"
                   "<tr><th scope=\"row\">Masse &agrave; vide</th><td>1&#160;088<sup class=\"reference\"><a>[1]</a></sup> kg</td></tr>"
                   "<tr><th scope=\"row\">Vitesse maximale</th><td>324 km/h</td></tr>"
                   "<tr><th scope=\"row\">Vide</th><td> </td></tr>"
                   "<tr><th colspan=\"2\" class=\"entete\">Dimensions</th></tr>"
                   "<tr><th scope=\"row\">Longueur</th><td>4 430 mm</td></tr>"
                   "<tr><th scope=\"row\">Cylindr&eacute;e</th><td>2 936 cm<sup>3</sup></td></tr>"
                   "</tbody></table><p>Texte.</p></div>">>).

%% Sections of label/value rows; references, images and empty rows out.
parse_infobox_test() ->
    ?assertEqual([#{name => <<>>, rows => [{<<"Marque">>, <<"Ferrari">>},
                                           {<<"Années de production"/utf8>>, <<"1987 - 1992">>}]},
                  #{name => <<"Masse et performances">>,
                    rows => [{<<"Masse à vide"/utf8>>, <<"1 088 kg"/utf8>>},
                             {<<"Vitesse maximale">>, <<"324 km/h">>}]},
                  #{name => <<"Dimensions">>, rows => [{<<"Longueur">>, <<"4 430 mm">>},
                                                       {<<"Cylindrée"/utf8>>, <<"2 936 cm³"/utf8>>}]}],
                 emquest_facts:parse_infobox(?INFOBOX)),
    ?assertEqual([], emquest_facts:parse_infobox(<<"<p>pas d'infobox</p>">>)).

%% A cell is cut to 200 characters at a word.
long_cell_test() ->
    Long = iolist_to_binary(lists:join(<<" ">>, lists:duplicate(80, <<"mot">>))),
    Html = <<"<table class=\"infobox\"><tr><th>Texte</th><td>", Long/binary, "</td></tr></table>">>,
    [#{rows := [{<<"Texte">>, V}]}] = emquest_facts:parse_infobox(Html),
    ?assert(string:length(V) =< 200),
    ?assertMatch(<<_:8, _/binary>>, V),
    ?assertEqual(<<"…"/utf8>>, string:slice(V, string:length(V) - 1)).

%% --- Wikidata ---------------------------------------------------------------

-define(CLAIMS, <<"{\"entities\":{\"Q1\":{\"claims\":{"
                  "\"P31\":[{\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"Q9\"}}}}],"
                  "\"P176\":[{\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"Q27586\"}}}}],"
                  "\"P2049\":[{\"mainsnak\":{\"datatype\":\"quantity\",\"datavalue\":{\"value\":"
                  "{\"amount\":\"+4358\",\"unit\":\"http://www.wikidata.org/entity/Q174789\"}}}}],"
                  "\"P1092\":[{\"mainsnak\":{\"datatype\":\"quantity\",\"datavalue\":{\"value\":"
                  "{\"amount\":\"+1337\",\"unit\":\"1\"}}}}],"
                  "\"P571\":[{\"mainsnak\":{\"datatype\":\"time\",\"datavalue\":{\"value\":"
                  "{\"time\":\"+1987-00-00T00:00:00Z\",\"precision\":9}}}}],"
                  "\"P646\":[{\"mainsnak\":{\"datatype\":\"external-id\",\"datavalue\":{\"value\":\"/m/04\"}}}],"
                  "\"P287\":[{\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"Q5\"}}}},"
                  "{\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"Q6\"}}}},"
                  "{\"rank\":\"deprecated\",\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"Q7\"}}}}]"
                  "}}}}">>).

%% Items, quantities and dates in property order; identifiers, "instance of"
%% and deprecated values left out.
parse_wikidata_test() ->
    ?assertEqual([{<<"P176">>, [{item, <<"Q27586">>}]},
                  {<<"P287">>, [{item, <<"Q5">>}, {item, <<"Q6">>}]},
                  {<<"P571">>, [{time, <<"+1987-00-00T00:00:00Z">>, 9}]},
                  {<<"P1092">>, [{quantity, <<"+1337">>, none}]},
                  {<<"P2049">>, [{quantity, <<"+4358">>, <<"Q174789">>}]}],
                 emquest_facts:parse_wikidata(?CLAIMS)),
    ?assertEqual([<<"P176">>, <<"Q27586">>, <<"P287">>, <<"Q5">>, <<"Q6">>, <<"P571">>,
                  <<"P1092">>, <<"P2049">>, <<"Q174789">>],
                 emquest_facts:ids(emquest_facts:parse_wikidata(?CLAIMS))),
    ?assertEqual([], emquest_facts:parse_wikidata(<<"garbage">>)),
    ?assertEqual([], emquest_facts:parse_wikidata(<<"{\"entities\":{}}">>)).

%% At most 3 values a property.
wikidata_max_values_test() ->
    Item = fun(Id) -> <<"{\"mainsnak\":{\"datatype\":\"wikibase-item\",\"datavalue\":{\"value\":{\"id\":\"",
                        Id/binary, "\"}}}}">> end,
    Json = <<"{\"entities\":{\"Q1\":{\"claims\":{\"P287\":[",
             (iolist_to_binary(lists:join(<<",">>, [Item(I) || I <- [<<"Q1">>, <<"Q2">>, <<"Q3">>, <<"Q4">>]])))/binary,
             "]}}}}">>,
    ?assertEqual([{<<"P287">>, [{item, <<"Q1">>}, {item, <<"Q2">>}, {item, <<"Q3">>}]}],
                 emquest_facts:parse_wikidata(Json)).

labels_test() ->
    Json = <<"{\"entities\":{\"P2049\":{\"labels\":{\"fr\":{\"value\":\"largeur\"}}},"
             "\"Q5\":{\"labels\":{\"en\":{\"value\":\"Leonardo Fioravanti\"}}},"
             "\"Q6\":{\"labels\":{}}}}">>,
    ?assertEqual(#{<<"P2049">> => <<"largeur">>, <<"Q5">> => <<"Leonardo Fioravanti">>},
                 emquest_facts:parse_labels(Json)),
    ?assertEqual(#{}, emquest_facts:parse_labels(<<"nope">>)).

value_text_test() ->
    L = #{<<"Q174789">> => <<"millimètre"/utf8>>, <<"Q11570">> => <<"kilogramme">>,
          <<"Q27586">> => <<"Ferrari">>},
    ?assertEqual(<<"4 358 mm"/utf8>>, emquest_facts:value_text({quantity, <<"+4358">>, <<"Q174789">>}, L)),
    ?assertEqual(<<"1 337"/utf8>>, emquest_facts:value_text({quantity, <<"+1337">>, none}, L)),
    ?assertEqual(<<"0,34">>, emquest_facts:value_text({quantity, <<"+0.34">>, none}, L)),
    ?assertEqual(<<"-12">>, emquest_facts:value_text({quantity, <<"-12">>, none}, L)),
    ?assertEqual(<<"1 254 kg">>, emquest_facts:value_text({quantity, <<"+1254">>, <<"Q11570">>}, L)),
    ?assertEqual(<<"1987">>, emquest_facts:value_text({time, <<"+1987-00-00T00:00:00Z">>, 9}, L)),
    ?assertEqual(<<"03/1987">>, emquest_facts:value_text({time, <<"+1987-03-00T00:00:00Z">>, 10}, L)),
    ?assertEqual(<<"21/03/1987">>, emquest_facts:value_text({time, <<"+1987-03-21T00:00:00Z">>, 11}, L)),
    ?assertEqual(<<"44 av. J.-C.">>, emquest_facts:value_text({time, <<"-0044-00-00T00:00:00Z">>, 9}, L)),
    ?assertEqual(<<"Ferrari">>, emquest_facts:value_text({item, <<"Q27586">>}, L)),
    ?assertEqual(<<"Bonjour">>, emquest_facts:value_text({text, <<"Bonjour">>}, L)),
    ?assertEqual(undefined, emquest_facts:value_text({item, <<"Q404">>}, L)).

%% --- aggregation ------------------------------------------------------------

%% Wikidata facts join the infobox rows with the same label (or a label the
%% row's starts with): the same value gains the second source, a different one
%% is shown beside it; the others go to a section of their own.
merge_test() ->
    Sections = [#{name => <<>>, rows => [{<<"Marque">>, <<"Ferrari">>}]},
                #{name => <<"Dimensions">>, rows => [{<<"Longueur">>, <<"4 430 mm">>},
                                                     {<<"Empattement">>, <<"2 450 mm">>},
                                                     {<<"Masse à vide"/utf8>>, <<"1 088 kg">>}]}],
    Wd = [{<<"fabricant">>, [<<"Ferrari">>]},
          {<<"longueur">>, [<<"4 358 mm"/utf8>>]}, {<<"empattement">>, [<<"2 450 mm"/utf8>>]},
          {<<"masse">>, [<<"1 254 kg"/utf8>>]}, {<<"conçu par"/utf8>>, [<<"Leonardo Fioravanti">>, <<"Pietro Camardella">>]}],
    %% "fabricant: Ferrari" is the "Marque" row's value: it gains [2], no new row
    ?assertEqual([#{name => <<>>, rows => [#{label => <<"Marque">>, values => [#{text => <<"Ferrari">>, sources => [1, 2]}]}]},
                  #{name => <<"Dimensions">>,
                    rows => [#{label => <<"Longueur">>, values => [#{text => <<"4 430 mm">>, sources => [1]},
                                                                  #{text => <<"4 358 mm"/utf8>>, sources => [2]}]},
                             #{label => <<"Empattement">>, values => [#{text => <<"2 450 mm">>, sources => [1, 2]}]},
                             #{label => <<"Masse à vide"/utf8>>, values => [#{text => <<"1 088 kg">>, sources => [1]},
                                                                             #{text => <<"1 254 kg"/utf8>>, sources => [2]}]}]},
                  #{name => <<"Autres données"/utf8>>,
                    rows => [#{label => <<"Conçu par"/utf8>>,
                               values => [#{text => <<"Leonardo Fioravanti, Pietro Camardella">>, sources => [2]}]}]}],
                 emquest_facts:merge(Sections, Wd)).

%% --- finding one ------------------------------------------------------------

fetch() ->
    Parse = iolist_to_binary(json:encode(#{parse => #{title => <<"Ferrari F40">>, text => ?INFOBOX,
                                                      properties => #{wikibase_item => <<"Q1">>}}})),
    Labels = <<"{\"entities\":{\"P176\":{\"labels\":{\"fr\":{\"value\":\"fabricant\"}}},"
               "\"P2049\":{\"labels\":{\"fr\":{\"value\":\"longueur\"}}},"
               "\"Q174789\":{\"labels\":{\"fr\":{\"value\":\"millimètre\"}}},"
               "\"Q27586\":{\"labels\":{\"fr\":{\"value\":\"Ferrari\"}}}}}"/utf8>>,
    fun(Url) ->
            case {binary:match(Url, <<"list=search">>), binary:match(Url, <<"action=parse">>),
                  binary:match(Url, <<"props=claims">>), binary:match(Url, <<"props=labels">>)} of
                {{_, _}, _, _, _} -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"Ferrari F40\"}]}}">>};
                {_, {_, _}, _, _} -> {ok, Parse};
                {_, _, {_, _}, _} -> {ok, ?CLAIMS};
                {_, _, _, {_, _}} -> {ok, Labels}
            end
    end.

opts(Fetch) -> #{fetch => Fetch, deadline => now_ms() + 5000}.

find_test() ->
    {ok, F} = emquest_facts:find(<<"fiche technique f40">>, opts(fetch())),
    ?assertEqual(<<"facts">>, maps:get(<<"kind">>, F)),
    ?assertEqual(<<"Ferrari F40">>, maps:get(<<"name">>, F)),
    ?assertEqual(<<"https://fr.wikipedia.org/wiki/Ferrari_F40">>, maps:get(<<"url">>, F)),
    ?assertEqual([#{<<"n">> => 1, <<"name">> => <<"Wikipédia"/utf8>>,
                    <<"url">> => <<"https://fr.wikipedia.org/wiki/Ferrari_F40">>},
                  #{<<"n">> => 2, <<"name">> => <<"Wikidata">>,
                    <<"url">> => <<"https://www.wikidata.org/wiki/Q1">>}],
                 maps:get(<<"sources">>, F)),
    %% Wikidata's maker is the "Marque" row's value, its length a second one
    [S1, S2, S3] = maps:get(<<"sections">>, F),
    ?assertNot(maps:is_key(<<"name">>, S1)),
    ?assertMatch([#{<<"label">> := <<"Marque">>,
                    <<"values">> := [#{<<"text">> := <<"Ferrari">>, <<"sources">> := [1, 2]}]} | _],
                 maps:get(<<"rows">>, S1)),
    ?assertEqual(<<"Masse et performances">>, maps:get(<<"name">>, S2)),
    ?assertMatch([#{<<"label">> := <<"Longueur">>,
                    <<"values">> := [#{<<"text">> := <<"4 430 mm">>, <<"sources">> := [1]},
                                     #{<<"text">> := <<"4 358 mm"/utf8>>, <<"sources">> := [2]}]} | _],
                 maps:get(<<"rows">>, S3)),
    %% the card encodes as JSON
    ?assert(is_binary(iolist_to_binary(json:encode(F)))).

%% No page naming the subject, or no infobox (3 rows at least): no sheet.
find_none_test() ->
    NoTitle = fun(_) -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"Autre chose\"}]}}">>} end,
    ?assertEqual(none, emquest_facts:find(<<"f40">>, opts(NoTitle))),
    NoBox = fun(Url) ->
                    case binary:match(Url, <<"list=search">>) of
                        {_, _} -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"F40\"}]}}">>};
                        nomatch -> {ok, <<"{\"parse\":{\"title\":\"F40\",\"text\":\"<p>homonymie</p>\"}}">>}
                    end
            end,
    ?assertEqual(none, emquest_facts:find(<<"f40">>, opts(NoBox))),
    ?assertEqual(none, emquest_facts:find(<<"f40">>, opts(fun(_) -> error end))),
    ?assertEqual(none, emquest_facts:find(<<"f40">>, opts(fun(_) -> erlang:error(boom) end))),
    %% past the deadline nothing is fetched
    Self = self(),
    Spy = fun(U) -> Self ! {fetched, U}, error end,
    ?assertEqual(none, emquest_facts:find(<<"f40">>, #{fetch => Spy, deadline => now_ms()})),
    receive {fetched, _} -> error(fetched) after 0 -> ok end.

%% An article without an infobox: the sheet from Wikidata alone, citing it only.
find_wikidata_only_test() ->
    Labels = <<"{\"entities\":{\"P176\":{\"labels\":{\"fr\":{\"value\":\"fabricant\"}}},"
               "\"P2049\":{\"labels\":{\"fr\":{\"value\":\"longueur\"}}},"
               "\"P571\":{\"labels\":{\"fr\":{\"value\":\"date de création\"}}},"
               "\"Q174789\":{\"labels\":{\"fr\":{\"value\":\"millimètre\"}}},"
               "\"Q27586\":{\"labels\":{\"fr\":{\"value\":\"Porsche\"}}}}}"/utf8>>,
    Parse = iolist_to_binary(json:encode(#{parse => #{title => <<"Porsche 911 GT3">>, text => <<"<p>Texte.</p>">>,
                                                      properties => #{wikibase_item => <<"Q1">>}}})),
    Fetch = fun(U) ->
                    case {binary:match(U, <<"list=search">>), binary:match(U, <<"action=parse">>),
                          binary:match(U, <<"props=claims">>)} of
                        {{_, _}, _, _} -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"Porsche 911 GT3\"}]}}">>};
                        {_, {_, _}, _} -> {ok, Parse};
                        {_, _, {_, _}} -> {ok, ?CLAIMS};
                        _ -> {ok, Labels}
                    end
            end,
    {ok, F} = emquest_facts:find(<<"porsche 911 GT3">>, opts(Fetch)),
    ?assertEqual([<<"Wikidata">>], [maps:get(<<"name">>, S) || S <- maps:get(<<"sources">>, F)]),
    ?assertEqual([1], [maps:get(<<"n">>, S) || S <- maps:get(<<"sources">>, F)]),
    [#{<<"rows">> := Rows} = Sec] = maps:get(<<"sections">>, F),
    ?assertNot(maps:is_key(<<"name">>, Sec)),
    ?assert(lists:all(fun(#{<<"values">> := Vs}) ->
                              [S || #{<<"sources">> := S} <- Vs] =:= [[1] || _ <- Vs]
                      end, Rows)),
    ?assertEqual([<<"Fabricant">>, <<"Date de création"/utf8>>, <<"Longueur">>],
                 [maps:get(<<"label">>, R) || R <- Rows]).

%% Wikidata alone with fewer than 3 facts makes no sheet.
find_wikidata_too_thin_test() ->
    Claims = <<"{\"entities\":{\"Q1\":{\"claims\":{\"P571\":[{\"mainsnak\":{\"datatype\":\"time\","
               "\"datavalue\":{\"value\":{\"time\":\"+1987-00-00T00:00:00Z\",\"precision\":9}}}}]}}}}">>,
    Labels = <<"{\"entities\":{\"P571\":{\"labels\":{\"fr\":{\"value\":\"date\"}}}}}">>,
    Parse = iolist_to_binary(json:encode(#{parse => #{title => <<"Porsche">>, text => <<"<p>x</p>">>,
                                                      properties => #{wikibase_item => <<"Q1">>}}})),
    Fetch = fun(U) ->
                    case {binary:match(U, <<"list=search">>), binary:match(U, <<"action=parse">>),
                          binary:match(U, <<"props=claims">>)} of
                        {{_, _}, _, _} -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"Porsche\"}]}}">>};
                        {_, {_, _}, _} -> {ok, Parse};
                        {_, _, {_, _}} -> {ok, Claims};
                        _ -> {ok, Labels}
                    end
            end,
    ?assertEqual(none, emquest_facts:find(<<"porsche">>, opts(Fetch))).

%% Wikidata failing: the infobox alone.
find_without_wikidata_test() ->
    F0 = fetch(),
    Fetch = fun(Url) ->
                    case binary:match(Url, <<"action=wbgetentities">>) of
                        {_, _} -> error;
                        nomatch -> F0(Url)
                    end
            end,
    {ok, F} = emquest_facts:find(<<"f40">>, opts(Fetch)),
    ?assertEqual([1], [maps:get(<<"n">>, S) || S <- maps:get(<<"sources">>, F)]),
    ?assertEqual(3, length(maps:get(<<"sections">>, F))).

%% --- the card ---------------------------------------------------------------

%% At most 40 rows, the tail of "Autres données" first; values of at most 200
%% characters.
card_caps_test() ->
    Row = fun(I) -> #{label => integer_to_binary(I), values => [#{text => <<"v">>, sources => [1]}]} end,
    Long = iolist_to_binary(lists:join(<<" ">>, lists:duplicate(100, <<"mot">>))),
    LongRow = #{label => <<"Long">>, values => [#{text => Long, sources => [2]}]},
    Sheet = #{title => <<"T">>, url => <<"https://fr.wikipedia.org/wiki/T">>,
              sources => [#{n => 1, name => <<"Wikipédia"/utf8>>, url => <<"https://fr.wikipedia.org/wiki/T">>}],
              sections => [#{name => <<>>, rows => [LongRow | [Row(I) || I <- lists:seq(1, 30)]]},
                           #{name => <<"Autres données"/utf8>>, rows => [Row(I) || I <- lists:seq(31, 60)]}]},
    Card = emquest_facts:to_card(Sheet),
    [S1, S2] = maps:get(<<"sections">>, Card),
    ?assertEqual(31, length(maps:get(<<"rows">>, S1))),
    ?assertEqual(9, length(maps:get(<<"rows">>, S2))),
    [#{<<"values">> := [#{<<"text">> := T}]} | _] = maps:get(<<"rows">>, S1),
    ?assert(string:length(T) =< 200),
    %% a sheet of 40 rows or fewer in the first section drops the others
    Small = Sheet#{sections := [#{name => <<>>, rows => [Row(I) || I <- lists:seq(1, 40)]},
                                #{name => <<"Autres données"/utf8>>, rows => [Row(41)]}]},
    ?assertEqual(1, length(maps:get(<<"sections">>, emquest_facts:to_card(Small)))).

%% --- the current infobox layout (trimmed from fr.wikipedia.org, Tour Eiffel) --

%% A div of captioned tables, one per section; the images, the legend, the
%% map table without rows, the wikidata pencil icons and the references out;
%% the paragraph after the div is not read.
-define(DIV_INFOBOX,
        <<"<p>Intro.</p><div class=\"infobox&#95;v3 infobox infobox--frwiki noarchive large\">"
          "<div class=\"entete\"><div>Tour Eiffel</div></div>"
          "<div><div class=\"images\"><span><a href=\"/wiki/F\"><img src=\"//x/a.jpg\" /></a></span></div>"
          "<div class=\"legend\">Le <a href=\"/wiki/C\">Champ-de-Mars</a> au premier plan.</div></div>"
          "<table><caption style=\"color:#000\">Pr&eacute;sentation</caption><tbody>"
          "<tr class=\"\"><th scope=\"row\">Type</th><td class=\"\"><div>\n<a href=\"/wiki/T\">Tour autoportante</a></div></td></tr>"
          "<tr class=\"\"><th scope=\"row\">Surnom(s)</th><td class=\"\"><div>\nla Dame de Fer"
          "<sup id=\"cite&#95;ref-1\" class=\"reference\"><a><span class=\"cite-bracket\">&#91;</span>1"
          "<span class=\"cite-bracket\">&#93;</span></a></sup></div></td></tr>"
          "<tr class=\"\"><th scope=\"row\">Hauteur</th><td class=\"\"><div>\n<a>330&#160;<abbr title=\"m&egrave;tre\">m</abbr>"
          " en 2022</a><br />Dernier &eacute;tage&#160;: 279,11 m</div></td></tr>"
          "<tr class=\"\"><th scope=\"row\">Site web</th><td class=\"\"><div>\n<span class=\"wd&#95;p856\"><a>www.toureiffel.paris</a>"
          "<span class=\"noprint wikidata-linkback\"><a><img alt=\"Voir et modifier\" src=\"//x/p.png\" /></a></span></span></div></td></tr>"
          "</tbody></table>"
          "<table class=\"DebutCarte\"><tbody><tr><td><div class=\"map\">carte</div></td></tr></tbody></table>"
          "<table><caption>Acc&egrave;s et transport</caption><tbody>"
          "<tr class=\"\"><th scope=\"row\">Gare</th><td class=\"\"><div>\n&#8201;Champ de Mars - Tour Eiffel</div></td></tr>"
          "</tbody></table></div>"
          "<p>La <b>tour Eiffel</b> est une tour de fer.</p><table><tr><th>Autre</th><td>table</td></tr></table>">>).

parse_infobox_div_test() ->
    ?assertEqual([#{name => <<"Présentation"/utf8>>,
                    rows => [{<<"Type">>, <<"Tour autoportante">>},
                             {<<"Surnom(s)">>, <<"la Dame de Fer">>},
                             {<<"Hauteur">>, <<"330 m en 2022 Dernier étage: 279,11 m"/utf8>>},
                             {<<"Site web">>, <<"www.toureiffel.paris">>}]},
                  #{name => <<"Accès et transport"/utf8>>,
                    rows => [{<<"Gare">>, <<"Champ de Mars - Tour Eiffel">>}]}],
                 emquest_facts:parse_infobox(?DIV_INFOBOX)),
    %% a div that never closes yields nothing
    ?assertEqual([], emquest_facts:parse_infobox(<<"<div class=\"infobox\"><table><tr><th>a</th><td>b</td></tr></table>">>)).

find_div_infobox_test() ->
    Parse = iolist_to_binary(json:encode(#{parse => #{title => <<"Tour Eiffel">>, text => ?DIV_INFOBOX}})),
    Fetch = fun(U) ->
                    case binary:match(U, <<"list=search">>) of
                        {_, _} -> {ok, <<"{\"query\":{\"search\":[{\"title\":\"Tour Eiffel\"}]}}">>};
                        nomatch -> {ok, Parse}
                    end
            end,
    {ok, F} = emquest_facts:find(<<"tour eiffel">>, opts(Fetch)),
    ?assertEqual([<<"Présentation"/utf8>>, <<"Accès et transport"/utf8>>],
                 [maps:get(<<"name">>, S) || S <- maps:get(<<"sections">>, F)]),
    ?assertEqual([1], [maps:get(<<"n">>, S) || S <- maps:get(<<"sources">>, F)]).

%% --- fix round 1 --------------------------------------------------------------

%% Elided particles are stripped: "l'arc" names "arc".
elision_test() ->
    ?assertEqual([<<"arc">>, <<"triomphe">>], emquest_facts:topic(<<"l'arc de triomphe">>)),
    ?assertEqual([<<"arc">>, <<"triomphe">>], emquest_facts:topic(<<"l’arc de triomphe"/utf8>>)),
    ?assertEqual([<<"ornithorynque">>], emquest_facts:topic(<<"qu'est-ce qu'un ornithorynque">>)),
    ?assertEqual([<<"ornithorynque">>], emquest_facts:topic(<<"qu'est-ce que l'ornithorynque ?">>)),
    ?assertEqual([<<"a380">>], emquest_facts:topic(<<"fiche technique de l'A380">>)),
    ?assertEqual([<<"ornithorynque">>], emquest_facts:topic(<<"c'est quoi un ornithorynque">>)),
    ?assert(emquest_facts:wanted(<<"l'arc de triomphe">>)),
    ?assert(emquest_facts:wanted(<<"qu'est-ce qu'un ornithorynque">>)),
    ?assert(emquest_facts:wanted(<<"fiche technique de l'a380">>)),
    Json = <<"{\"query\":{\"search\":[{\"title\":\"Arc de triomphe de l'Étoile\"},"
             "{\"title\":\"Airbus A380\"}]}}"/utf8>>,
    ?assertEqual({ok, <<"Arc de triomphe de l'Étoile"/utf8>>},
                 emquest_facts:pick_title(Json, emquest_facts:topic(<<"l'arc de triomphe">>))),
    ?assertEqual({ok, <<"Airbus A380">>},
                 emquest_facts:pick_title(Json, emquest_facts:topic(<<"fiche technique de l'a380">>))).

%% Wikidata ids end the string: no trailing newline.
qid_strict_test() ->
    Parse = iolist_to_binary(json:encode(#{parse => #{title => <<"Ferrari F40">>, text => ?INFOBOX,
                                                      properties => #{wikibase_item => <<"Q1\n">>}}})),
    F0 = fetch(),
    Self = self(),
    Fetch = fun(U) ->
                    case binary:match(U, <<"action=parse">>) of
                        {_, _} -> {ok, Parse};
                        nomatch ->
                            case binary:match(U, <<"wbgetentities">>) of
                                {_, _} -> Self ! wikidata_fetched, error;
                                nomatch -> F0(U)
                            end
                    end
            end,
    {ok, F} = emquest_facts:find(<<"f40">>, opts(Fetch)),
    ?assertEqual([1], [maps:get(<<"n">>, S) || S <- maps:get(<<"sources">>, F)]),
    receive wikidata_fetched -> error(fetched) after 0 -> ok end.

%% A malformed Wikidata value drops the Wikidata half, never the infobox.
malformed_wikidata_test() ->
    Bad = <<"{\"entities\":{\"Q1\":{\"claims\":{\"P2049\":[{\"mainsnak\":{\"datatype\":\"quantity\","
            "\"datavalue\":{\"value\":{\"amount\":4358,\"unit\":7}}}}]}}}}">>,
    F0 = fetch(),
    Fetch = fun(U) ->
                    case binary:match(U, <<"props=claims">>) of
                        {_, _} -> {ok, Bad};
                        nomatch -> F0(U)
                    end
            end,
    {ok, F} = emquest_facts:find(<<"f40">>, opts(Fetch)),
    ?assertEqual([1], [maps:get(<<"n">>, S) || S <- maps:get(<<"sources">>, F)]),
    ?assertEqual(3, length(maps:get(<<"sections">>, F))).
