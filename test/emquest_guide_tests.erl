-module(emquest_guide_tests).
-include_lib("eunit/include/eunit.hrl").

-define(MARMITON, <<"https://www.marmiton.org/recettes/recherche.aspx?aqt=">>).
-define(G750, <<"https://www.750g.com/recherche/?q=">>).

now_ms() -> erlang:monotonic_time(millisecond).

%% --- which questions --------------------------------------------------------

kind_test() ->
    [?assert(emquest_guide:is_recipe(Q))
     || Q <- [<<"recette tarte aux fraises">>, <<"Recettes de crêpes"/utf8>>,
              <<"comment on fait une pâte à crêpes ?"/utf8>>,
              <<"comment préparer un bœuf bourguignon"/utf8>>,
              <<"comment faire des gaufres">>]],
    [?assertNot(emquest_guide:is_recipe(Q))
     || Q <- [<<"histoire de la tarte tatin">>, <<"comment fonctionne un moteur électrique ?"/utf8>>,
              <<"comment s'appelle le président du Brésil ?"/utf8>>,
              <<"comment est mort Napoléon ?"/utf8>>, <<"comment ça marche ?"/utf8>>,
              <<"qui a écrit Le Petit Prince ?"/utf8>>, <<"la recetteuse du club">>,
              <<"comment monter un PC">>, <<"tuto soudure étain"/utf8>>]].

kind_table_test() ->
    [?assertEqual(recipe, emquest_guide:kind(Q))
     || Q <- [<<"recette tarte aux fraises">>, <<"Recettes de crêpes"/utf8>>,
              <<"comment on fait une pâte à crêpes ?"/utf8>>,
              <<"comment préparer un bœuf bourguignon"/utf8>>,
              <<"comment faire des gaufres">>]],
    [?assertEqual(howto, emquest_guide:kind(Q))
     || Q <- [<<"comment monter un PC">>, <<"Comment changer un pneu de vélo ?"/utf8>>,
              <<"comment faire pour installer Linux">>, <<"tuto soudure étain"/utf8>>,
              <<"monter une étagère étape par étape"/utf8>>,
              <<"et comment je peux réparer une fuite ?"/utf8>>]],
    [?assertEqual(none, emquest_guide:kind(Q))
     || Q <- [<<"comment fonctionne un moteur électrique ?"/utf8>>,
              <<"comment s'appelle le président du Brésil ?"/utf8>>,
              <<"comment est mort Napoléon ?"/utf8>>, <<"comment ça marche ?"/utf8>>,
              <<"pourquoi le ciel est bleu">>, <<"et la hauteur ?">>,
              <<"est-ce que la tour Eiffel est ouverte le dimanche matin ?">>,
              <<"quelle est la plus haute montagne de France métropolitaine ?"/utf8>>]],
    [?assertEqual(facts, emquest_guide:kind(Q))
     || Q <- [<<"f40">>, <<"fiche technique du rafale">>, <<"tour eiffel">>,
              <<"c'est quoi la tour Eiffel ?">>, <<"viaduc de millau">>]],
    ?assertEqual(recipe, emquest_guide:kind(<<"recette tarte">>)),
    ?assertEqual(howto, emquest_guide:kind(<<"comment monter un pc">>)),
    ?assertEqual(disabled, emquest_guide:start(<<"pourquoi le ciel est bleu">>)).

%% `[guide] facts = off': a thing question gets no sheet.
facts_switch_test() ->
    Home = os:getenv("HOME"),
    Dir = filename:join(os:getenv("TEMP", "/tmp"), "emquest_facts_switch_" ++ integer_to_list(erlang:unique_integer([positive]))),
    os:putenv("HOME", Dir),
    File = queen:conf_path(),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, <<"[guide]
facts = off
">>),
    emconf:flush(),
    try
        ?assertEqual(none, emquest_guide:kind(<<"f40">>)),
        ?assertEqual(disabled, emquest_guide:start(<<"f40">>)),
        ?assertEqual(recipe, emquest_guide:kind(<<"recette tarte">>))
    after
        case Home of
            false -> os:unsetenv("HOME");
            H -> os:putenv("HOME", H)
        end,
        emconf:flush()
    end.

not_recipe_test() ->
    ?assertEqual(false, emquest_guide:is_recipe(<<"tour eiffel">>)),
    ?assertEqual(false, emquest_guide:is_recipe(<<"comment fonctionne un moteur">>)),
    ?assertEqual(disabled, emquest_guide:start(<<"comment fonctionne un moteur">>)),
    ?assertEqual(none, emquest_guide:await(disabled, now_ms() + 1000)),
    %% no fetch at all for a question that is nothing to look up
    Self = self(),
    Fetch = fun(U) -> Self ! {fetched, U}, error end,
    ?assertEqual(none, emquest_guide:find(<<"comment fonctionne un moteur">>,
                                          #{fetch => Fetch, deadline => now_ms() + 500})),
    receive {fetched, _} -> error(fetched) after 0 -> ok end.

topic_test() ->
    ?assertEqual(<<"tarte fraises">>, emquest_guide:topic(<<"recette tarte aux fraises">>)),
    ?assertEqual(<<"crêpes"/utf8>>, emquest_guide:topic(<<"comment faire des crêpes ?"/utf8>>)),
    ?assertEqual(none, emquest_guide:topic(<<"et la recette ?">>)).

%% --- search results ---------------------------------------------------------

parse_marmiton_test() ->
    Html = <<"<a href=\"/recettes/recette_the-tarte-aux-fraises_22726.aspx\">a</a>"
             "<a href=\"/recettes/recette_the-tarte-aux-fraises_22726.aspx\">again</a>"
             "<a href=\"https://www.marmiton.org/recettes/recette_tarte-nuage_83823.aspx\">b</a>"
             "<a href=\"/recettes/index/categorie/tarte/\">category</a>">>,
    ?assertEqual([<<"https://www.marmiton.org/recettes/recette_the-tarte-aux-fraises_22726.aspx">>,
                  <<"https://www.marmiton.org/recettes/recette_tarte-nuage_83823.aspx">>],
                 emquest_guide:parse_marmiton(Html)),
    ?assertEqual([], emquest_guide:parse_marmiton(<<"<html></html>">>)).

parse_750g_test() ->
    Html = <<"<a href=\"https://www.750g.com/tarte-aux-fraises-r74192.htm\">a</a>"
             "<a href=\"https://www.750g.com/recettes_desserts.htm\">rubrique</a>"
             "<a href=\"https://www.750g.com/tartelettes-r25087.htm\">b</a>">>,
    ?assertEqual([<<"https://www.750g.com/tarte-aux-fraises-r74192.htm">>,
                  <<"https://www.750g.com/tartelettes-r25087.htm">>],
                 emquest_guide:parse_750g(Html)).

%% Articles only: one path segment with dashes, no special or expert pages.
parse_wikihow_test() ->
    Html = <<"<a href=\"https://fr.wikihow.com/assembler-un-ordinateur\">a</a>"
             "<a href=\"https://fr.wikihow.com/Expert.e.s\">experts</a>"
             "<a href=\"https://fr.wikihow.com/Cat%C3%A9gorie:Ordinateurs\">cat</a>"
             "<a href=\"https://fr.wikihow.com/assembler-un-ordinateur#step\">again</a>"
             "<a href=\"https://fr.wikihow.com/wikiHowTo?search=x\">search</a>"
             "<a href=\"https://fr.wikihow.com/formater-un-PC\">b</a>">>,
    ?assertEqual([<<"https://fr.wikihow.com/assembler-un-ordinateur">>,
                  <<"https://fr.wikihow.com/formater-un-PC">>],
                 emquest_guide:parse_wikihow(Html)).

%% --- schema.org Recipe ------------------------------------------------------

-define(URL, <<"https://www.marmiton.org/recettes/recette_x_1.aspx">>).

page(Json) ->
    <<"<html><head><script type=\"application/ld+json\">{broken</script>"
      "<script type=\"application/ld+json\">", Json/binary, "</script></head></html>">>.

%% Steps as HowToStep objects (a name repeating the text is no title), text
%% with HTML and entities.
parse_recipe_test() ->
    Html = page(<<"{\"@context\":\"https://schema.org\",\"@type\":\"Recipe\","
                  "\"name\":\"Tarte aux fraises\",\"recipeYield\":\"6 personnes\","
                  "\"totalTime\":\"PT1H30M\",\"prepTime\":\"PT20M\",\"cookTime\":\"PT25M\","
                  "\"recipeIngredient\":[\"250 g de farine\",\"500 g de fraises\"],"
                  "\"recipeInstructions\":[{\"@type\":\"HowToStep\",\"name\":\"Pr&eacute;chauffer le four\","
                  "\"text\":\"Pr&eacute;chauffer le four &agrave; 180&deg;C.\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"<p>Cuire la p&acirc;te   &amp; laisser\\nrefroidir.</p>\"}]}">>),
    ?assertEqual({ok, #{<<"kind">> => <<"recipe">>, <<"name">> => <<"Tarte aux fraises">>,
                        <<"ingredients">> => [<<"250 g de farine">>, <<"500 g de fraises">>],
                        <<"steps">> => [#{<<"text">> => <<"Préchauffer le four à 180°C."/utf8>>},
                                        #{<<"text">> => <<"Cuire la pâte & laisser refroidir."/utf8>>}],
                        <<"yield">> => <<"6 personnes">>,
                        <<"total_time">> => <<"1 h 30 min">>,
                        <<"prep_time">> => <<"20 min">>,
                        <<"cook_time">> => <<"25 min">>,
                        <<"url">> => ?URL, <<"site">> => <<"www.marmiton.org">>}},
                 emquest_guide:parse_recipe(Html, ?URL)).

%% In an @graph, sections of steps, a numeric yield, a list @type.
parse_recipe_graph_sections_test() ->
    Html = page(<<"{\"@context\":\"https://schema.org\",\"@graph\":[{\"@type\":\"WebPage\"},"
                  "{\"@type\":[\"Recipe\"],\"name\":\"Cr&ecirc;pes\",\"recipeYield\":4,"
                  "\"recipeIngredient\":[\"farine\"],"
                  "\"recipeInstructions\":[{\"@type\":\"HowToSection\",\"name\":\"P&acirc;te\","
                  "\"itemListElement\":[{\"@type\":\"HowToStep\",\"text\":\"M&eacute;langer.\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"Reposer 1 h.\"}]}]}]}">>),
    {ok, R} = emquest_guide:parse_recipe(Html, ?URL),
    ?assertEqual(<<"Crêpes"/utf8>>, maps:get(<<"name">>, R)),
    Steps = [#{<<"text">> => <<"Mélanger."/utf8>>}, #{<<"text">> => <<"Reposer 1 h.">>}],
    ?assertEqual(Steps, maps:get(<<"steps">>, R)),
    ?assertEqual([#{<<"name">> => <<"Pâte"/utf8>>, <<"steps">> => Steps}], maps:get(<<"sections">>, R)),
    ?assertEqual(<<"4">>, maps:get(<<"yield">>, R)),
    ?assertNot(maps:is_key(<<"total_time">>, R)).

%% Steps as one text (lines), in a top-level list of objects; yield as a list.
parse_recipe_text_steps_test() ->
    Html = page(<<"[{\"@type\":\"Organization\"},{\"@type\":\"Recipe\",\"name\":\"Gaufres\","
                  "\"recipeYield\":[\"8\",\"8 gaufres\"],\"recipeIngredient\":[\"lait\"],"
                  "\"recipeInstructions\":\"M&eacute;langer.\\n\\nCuire.\"}]">>),
    {ok, R} = emquest_guide:parse_recipe(Html, ?URL),
    ?assertEqual([#{<<"text">> => <<"Mélanger."/utf8>>}, #{<<"text">> => <<"Cuire.">>}],
                 maps:get(<<"steps">>, R)),
    ?assertEqual(<<"8 gaufres">>, maps:get(<<"yield">>, R)).

%% A site cutting its sentences into steps (Marmiton's ratatouille): a step
%% starting in lowercase continues the one before.
parse_recipe_fragments_test() ->
    Html = page(<<"{\"@type\":\"Recipe\",\"name\":\"Ratatouille\",\"recipeIngredient\":[\"tomates\"],"
                  "\"recipeInstructions\":[{\"@type\":\"HowToStep\",\"text\":\"Coupez les tomates en quartiers,\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"les aubergines en rondelles.\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"Emincez les poivrons\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"et l'oignon en rouelles.\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"Salez.\"}]}">>),
    {ok, R} = emquest_guide:parse_recipe(Html, ?URL),
    ?assertEqual([#{<<"text">> => <<"Coupez les tomates en quartiers, les aubergines en rondelles.">>},
                  #{<<"text">> => <<"Emincez les poivrons et l'oignon en rouelles.">>},
                  #{<<"text">> => <<"Salez.">>}],
                 maps:get(<<"steps">>, R)).

%% A recipe needs ingredients and steps.
parse_recipe_incomplete_or_none_test() ->
    ?assertEqual(none, emquest_guide:parse_recipe(page(<<"{\"@type\":\"Recipe\",\"name\":\"x\","
                                                          "\"recipeIngredient\":[\"a\"]}">>), ?URL)),
    ?assertEqual(none, emquest_guide:parse_recipe(page(<<"{\"@type\":\"Article\"}">>), ?URL)),
    ?assertEqual(none, emquest_guide:parse_recipe(<<"<html></html>">>, ?URL)).

%% Malformed JSON-LD never crashes: another block is used, or none.
bad_jsonld_test() ->
    Valid = <<"{\"@type\":\"Recipe\",\"name\":\"Gaufres\",\"recipeIngredient\":[\"lait\"],"
              "\"recipeInstructions\":\"Cuire.\"}">>,
    Html = <<"<script type=\"application/ld+json\">{not json</script>"
             "<script type=\"application/ld+json\">", Valid/binary, "</script>">>,
    ?assertMatch({ok, #{<<"name">> := <<"Gaufres">>}}, emquest_guide:parse_recipe(Html, ?URL)),
    Bad = <<"<script type=\"application/ld+json\">{not json</script>">>,
    ?assertEqual(none, emquest_guide:parse_recipe(Bad, ?URL)),
    ?assertEqual(none, emquest_guide:parse_recipe(<<"<script type=\"application/ld+json\">",
                                                    "\"just a string\"</script>">>, ?URL)).

%% Text with markup keeps its characters: escaping is the renderer's job.
parse_recipe_markup_text_test() ->
    Html = page(<<"{\"@type\":\"Recipe\",\"name\":\"A &quot;B&quot;\",\"recipeIngredient\":[\"x &lt;i&gt;\"],"
                  "\"recipeInstructions\":\"Cuire &quot;bien&quot;.\"}">>),
    {ok, R} = emquest_guide:parse_recipe(Html, ?URL),
    ?assertEqual(<<"A \"B\"">>, maps:get(<<"name">>, R)),
    ?assertEqual([<<"x <i>">>], maps:get(<<"ingredients">>, R)).

%% pixazur.fr's shape: titled steps, tools, total time.
parse_howto_test() ->
    Html = page(<<"{\"@context\":\"https://schema.org\",\"@type\":\"HowTo\","
                  "\"name\":\"Monter son PC soi-m&ecirc;me\",\"totalTime\":\"PT4H\","
                  "\"tool\":[{\"@type\":\"HowToTool\",\"name\":\"Tournevis cruciforme\"},\"Lampe\"],"
                  "\"supply\":[{\"@type\":\"HowToSupply\",\"name\":\"P&acirc;te thermique\"}],"
                  "\"step\":[{\"@type\":\"HowToStep\",\"position\":1,\"name\":\"Pr&eacute;parer le bo&icirc;tier\","
                  "\"text\":\"Retirez les panneaux lat&eacute;raux.\"},"
                  "{\"@type\":\"HowToStep\",\"name\":\"Installer le processeur\","
                  "\"text\":\"Soulevez le levier du socket.\"}]}">>),
    HUrl = <<"https://pixazur.fr/guide-montage-pc">>,
    ?assertEqual({ok, #{<<"kind">> => <<"howto">>, <<"name">> => <<"Monter son PC soi-même"/utf8>>,
                        <<"supplies">> => [<<"Pâte thermique"/utf8>>],
                        <<"tools">> => [<<"Tournevis cruciforme">>, <<"Lampe">>],
                        <<"total_time">> => <<"4 h">>,
                        <<"steps">> => [#{<<"title">> => <<"Préparer le boîtier"/utf8>>,
                                          <<"text">> => <<"Retirez les panneaux latéraux."/utf8>>},
                                        #{<<"title">> => <<"Installer le processeur">>,
                                          <<"text">> => <<"Soulevez le levier du socket.">>}],
                        <<"url">> => HUrl, <<"site">> => <<"pixazur.fr">>}},
                 emquest_guide:parse_howto(Html, HUrl)),
    %% a HowTo is no recipe
    ?assertEqual(none, emquest_guide:parse_recipe(Html, HUrl)).

%% wikiHow's shape: sections of untitled steps, a decorated name in mainEntity.
parse_howto_wikihow_test() ->
    Html = page(<<"{\"@type\":\"WebPage\",\"mainEntity\":{\"@type\":\"HowTo\","
                  "\"name\":\"Comment assembler un ordinateur (avec images) - wikiHow\","
                  "\"step\":[{\"@type\":\"HowToSection\",\"name\":\"Choisir\",\"itemListElement\":"
                  "[{\"@type\":\"HowToStep\",\"text\":\"D&eacute;terminez les t&acirc;ches.\"}]},"
                  "{\"@type\":\"HowToSection\",\"name\":\"Monter\",\"itemListElement\":"
                  "[{\"@type\":\"HowToStep\",\"text\":\"Ouvrez le bo&icirc;tier.\"},"
                  "{\"@type\":\"HowToStep\",\"text\":\"Posez la carte m&egrave;re.\"}]}]}}">>),
    {ok, G} = emquest_guide:parse_howto(Html, <<"https://fr.wikihow.com/assembler-un-ordinateur">>),
    ?assertEqual(<<"Comment assembler un ordinateur">>, maps:get(<<"name">>, G)),
    ?assertEqual(3, length(maps:get(<<"steps">>, G))),
    ?assertEqual([<<"Choisir">>, <<"Monter">>],
                 [maps:get(<<"name">>, S) || S <- maps:get(<<"sections">>, G)]),
    ?assertNot(maps:is_key(<<"supplies">>, G)),
    ?assertNot(maps:is_key(<<"tools">>, G)),
    ?assertNot(maps:is_key(<<"total_time">>, G)),
    ?assertEqual(<<"fr.wikihow.com">>, maps:get(<<"site">>, G)).

%% A long untitled step (wikiHow: an action, then its explanation) is titled by
%% its first sentence, so the action reads first; a short one stays as is.
parse_howto_long_step_test() ->
    Long = <<"Téléchargez la distribution Linux de votre choix. Les distributions sont "
             "disponibles en téléchargement libre sous forme d'images disques. Vous pourrez "
             "les trouver sur les sites des communautés qui les distribuent."/utf8>>,
    Html = page(<<"{\"@type\":\"HowTo\",\"name\":\"Installer Linux\",\"step\":[{\"text\":\"",
                  Long/binary, "\"},{\"text\":\"Red&eacute;marrez.\"}]}">>),
    {ok, G} = emquest_guide:parse_howto(Html, ?URL),
    ?assertEqual([#{<<"title">> => <<"Téléchargez la distribution Linux de votre choix."/utf8>>,
                    <<"text">> => <<"Les distributions sont disponibles en téléchargement libre sous forme "
                                    "d'images disques. Vous pourrez les trouver sur les sites des "
                                    "communautés qui les distribuent."/utf8>>},
                  #{<<"text">> => <<"Redémarrez."/utf8>>}],
                 maps:get(<<"steps">>, G)).

%% A tutorial needs 2 steps at least.
parse_howto_too_short_test() ->
    ?assertEqual(none, emquest_guide:parse_howto(
                         page(<<"{\"@type\":\"HowTo\",\"name\":\"x\",\"step\":[{\"text\":\"un\"}]}">>),
                         ?URL)).

duration_test() ->
    ?assertEqual(<<"1 h 30 min">>, emquest_guide:duration(<<"PT1H30M">>)),
    ?assertEqual(<<"45 min">>, emquest_guide:duration(<<"PT45M">>)),
    ?assertEqual(<<"2 h">>, emquest_guide:duration(<<"PT2H">>)),
    ?assertEqual(<<"1 j 2 h">>, emquest_guide:duration(<<"P1DT2H">>)),
    ?assertEqual(undefined, emquest_guide:duration(<<"PT0M">>)),
    ?assertEqual(undefined, emquest_guide:duration(<<"bientôt"/utf8>>)).

%% --- relevance --------------------------------------------------------------

relevant_test() ->
    C = fun(Name, Url) -> #{<<"name">> => Name, <<"url">> => Url} end,
    T = <<"tarte fraises">>,
    ?assert(emquest_guide:relevant(C(<<"'The' tarte aux fraises : la meilleure recette">>,
                                     <<"https://x.fr/1">>), T)),
    ?assertNot(emquest_guide:relevant(C(<<"Tarte au citron meringuée"/utf8>>, <<"https://x.fr/2">>), T)),
    %% the address counts too
    ?assert(emquest_guide:relevant(C(<<"La meilleure de toutes">>,
                                     <<"https://x.fr/tarte-aux-fraises-r1.htm">>), T)),
    %% ligatures and accents
    ?assert(emquest_guide:relevant(C(<<"Boeuf bourguignon">>, <<"https://x.fr/b">>),
                                   emquest_guide:topic(<<"recette bœuf bourguignon"/utf8>>))),
    %% 4 subject words or more: one may be missing
    ?assert(emquest_guide:relevant(C(<<"Gateau chocolat noisettes">>, <<"https://x.fr/g">>),
                                   <<"gateau chocolat noisettes amandes">>)),
    ?assertNot(emquest_guide:relevant(C(<<"Gateau chocolat">>, <<"https://x.fr/g">>),
                                      <<"gateau chocolat noisettes amandes">>)),
    %% no subject: any
    ?assert(emquest_guide:relevant(C(<<"Tout">>, <<"https://x.fr/t">>), none)).

relevant_howto_test() ->
    G = fun(Name) -> #{<<"name">> => Name, <<"url">> => <<"https://x.fr/a">>} end,
    H = fun(Name) -> #{<<"kind">> => <<"howto">>, <<"name">> => Name,
                       <<"url">> => <<"https://x.fr/a">>} end,
    Pc = emquest_guide:topic(<<"comment monter un PC">>),
    ?assert(emquest_guide:relevant(H(<<"Guide montage PC : monter son PC étape par étape"/utf8>>), Pc)),
    ?assertNot(emquest_guide:relevant(
                 #{<<"kind">> => <<"howto">>, <<"name">> => <<"Comment augmenter la RAM sur un PC">>,
                   <<"url">> => <<"https://fr.wikihow.com/augmenter-la-RAM-sur-un-PC">>}, Pc)),
    ?assertNot(emquest_guide:relevant(H(<<"Comment changer un pneu de voiture">>),
                                      emquest_guide:topic(<<"comment changer un pneu de vélo"/utf8>>))),
    %% 4 subject words or more: one may be missing
    ?assert(emquest_guide:relevant(H(<<"Monter son PC gamer">>),
                                   emquest_guide:topic(<<"comment monter un PC gamer silencieux">>))),
    %% a tutorial's title with more than 2 words beyond the subject is another task
    ?assertNot(emquest_guide:relevant(H(<<"Comment monter un PC virtuel sur votre périphérique USB"/utf8>>), Pc)),
    ?assert(emquest_guide:relevant(H(<<"Comment installer Linux: 13 étapes"/utf8>>),
                                   emquest_guide:topic(<<"comment installer Linux">>))),
    ?assert(emquest_guide:relevant(H(<<"Comment faire pousser un plant de tomate">>),
                                   emquest_guide:topic(<<"comment planter des tomates">>))),
    ?assert(emquest_guide:relevant(H(<<"Monter son PC soi-même"/utf8>>), Pc)),
    %% a few synonyms count: wikiHow says "remplacer", "nouer", "ordinateur"
    Velo = emquest_guide:topic(<<"comment changer un pneu de vélo"/utf8>>),
    ?assert(emquest_guide:relevant(H(<<"Comment remplacer le pneu d'un vélo"/utf8>>), Velo)),
    ?assert(emquest_guide:relevant(H(<<"Comment nouer une cravate">>),
                                   emquest_guide:topic(<<"tuto noeud de cravate">>))),
    ?assert(emquest_guide:relevant(H(<<"Comment assembler un ordinateur">>), Pc)),
    ?assertNot(emquest_guide:relevant(H(<<"Comment formater un PC">>), Pc)),
    ?assertNot(emquest_guide:relevant(H(<<"Comment remplacer le pneu d'une voiture">>), Velo)),
    %% synonyms are for tutorials: a recipe title keeps the plain rule
    ?assertNot(emquest_guide:relevant(G(<<"Comment assembler un ordinateur">>), Pc)).

synonym_topic_test() ->
    ?assertEqual(<<"assembler ordinateur">>, emquest_guide:synonym_topic(<<"comment monter un PC">>)),
    ?assertEqual(none, emquest_guide:synonym_topic(<<"tuto soudure étain"/utf8>>)),
    ?assertEqual(none, emquest_guide:synonym_topic(<<"et la recette ?">>)).

%% --- finding one ------------------------------------------------------------

recipe_page(Name) ->
    page(<<"{\"@type\":\"Recipe\",\"name\":\"", Name/binary, "\",\"recipeIngredient\":[\"a\"],"
           "\"recipeInstructions\":\"Faire.\"}">>).

marmiton_links(Paths) ->
    iolist_to_binary([["<a href=\"/recettes/recette_", P, ".aspx\">x</a>"] || P <- Paths]).

g750_links(Paths) ->
    iolist_to_binary([["<a href=\"https://www.750g.com/", P, ".htm\">x</a>"] || P <- Paths]).

%% The first result in result order (Marmiton's) wins, even when a later page
%% answers first; the sites are searched with the subject words.
find_test() ->
    Self = self(),
    Fetch = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", Q/binary>>) ->
                    Self ! {marmiton, Q}, {ok, marmiton_links([<<"tarte-aux-fraises_1">>])};
               (<<"https://www.750g.com/recherche/?q=", Q/binary>>) ->
                    Self ! {g750, Q}, {ok, g750_links([<<"tarte-aux-fraises-r1">>])};
               (<<"https://www.marmiton.org/recettes/recette_", _/binary>>) ->
                    timer:sleep(50), {ok, recipe_page(<<"Tarte aux fraises M">>)};
               (<<"https://www.750g.com/", _/binary>>) -> {ok, recipe_page(<<"Tarte aux fraises G">>)};
               (_) -> error
            end,
    {ok, R} = emquest_guide:find(<<"recette tarte aux fraises">>,
                                 #{fetch => Fetch, deadline => now_ms() + 2000}),
    ?assertEqual(<<"Tarte aux fraises M">>, maps:get(<<"name">>, R)),
    ?assertEqual(<<"https://www.marmiton.org/recettes/recette_tarte-aux-fraises_1.aspx">>,
                 maps:get(<<"url">>, R)),
    ?assertEqual(<<"www.marmiton.org">>, maps:get(<<"site">>, R)),
    ?assertEqual(<<"recipe">>, maps:get(<<"kind">>, R)),
    receive {marmiton, Q} -> ?assertEqual(<<"tarte%20fraises">>, Q)
    after 0 -> error(no_marmiton)
    end,
    receive {g750, Q2} -> ?assertEqual(<<"tarte%20fraises">>, Q2)
    after 500 -> error(no_750g)
    end.

%% A page without a recipe, failing, or about another subject is skipped.
find_skips_pages_test() ->
    Fetch = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
                    {ok, marmiton_links([<<"a_1">>, <<"b_2">>, <<"c_3">>])};
               (<<"https://www.750g.com/recherche/?q=", _/binary>>) -> error;
               (<<"https://www.marmiton.org/recettes/recette_a_1.aspx">>) -> {ok, <<"<html>no recipe</html>">>};
               (<<"https://www.marmiton.org/recettes/recette_b_2.aspx">>) -> error;
               (<<"https://www.marmiton.org/recettes/recette_c_3.aspx">>) ->
                    {ok, recipe_page(<<"Tarte aux fraises">>)}
            end,
    ?assertMatch({ok, #{<<"name">> := <<"Tarte aux fraises">>}},
                 emquest_guide:find(<<"recette tarte aux fraises">>,
                                    #{fetch => Fetch, deadline => now_ms() + 2000})).

%% "Tarte au citron" listed first is not a "tarte aux fraises".
off_subject_test() ->
    Fetch = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
                    {ok, marmiton_links([<<"tarte-au-citron_1">>, <<"tarte-aux-fraises_2">>])};
               (<<"https://www.750g.com/recherche/?q=", _/binary>>) -> {ok, <<>>};
               (<<"https://www.marmiton.org/recettes/recette_tarte-au-citron_1.aspx">>) ->
                    {ok, recipe_page(<<"Tarte au citron">>)};
               (<<"https://www.marmiton.org/recettes/recette_tarte-aux-fraises_2.aspx">>) ->
                    {ok, recipe_page(<<"Tarte aux fraises">>)}
            end,
    ?assertMatch({ok, #{<<"name">> := <<"Tarte aux fraises">>}},
                 emquest_guide:find(<<"recette tarte aux fraises">>,
                                    #{fetch => Fetch, deadline => now_ms() + 2000})).

%% wikiHow lists its results in no useful order: the links naming the subject
%% are the ones fetched, even when they come after the first 3 results.
find_howto_filters_links_test() ->
    Links = iolist_to_binary(
              [["<a href=\"https://fr.wikihow.com/", P, "\">x</a>"]
               || P <- ["assortir-une-cravate", "confectionner-une-cravate", "faire-des-noeuds",
                        "nettoyer-une-cravate", "nouer-une-cravate"]]),
    Fetch = fun(<<"https://fr.wikihow.com/wikiHowTo?search=", _/binary>>) -> {ok, Links};
               (<<"https://fr.wikihow.com/nouer-une-cravate">>) ->
                    {ok, howto_page(<<"Comment nouer une cravate">>)};
               (U) -> error({fetched, U})
            end,
    ?assertMatch({ok, #{<<"name">> := <<"Comment nouer une cravate">>}},
                 emquest_guide:find(<<"tuto noeud de cravate">>,
                                    #{fetch => Fetch, deadline => now_ms() + 2000})).

howto_page(Name) ->
    page(<<"{\"@type\":\"HowTo\",\"name\":\"", Name/binary, "\",\"step\":"
           "[{\"text\":\"Installez le processeur.\"},{\"text\":\"Fixez la carte mère.\"}]}"/utf8>>).

%% A tutorial question searches wikiHow (not the recipe sites), with the
%% question's words and with their synonyms.
find_howto_test() ->
    Self = self(),
    Fetch = fun(<<"https://fr.wikihow.com/wikiHowTo?search=", Q/binary>>) ->
                    Self ! {wikihow, Q},
                    {ok, <<"<a href=\"https://fr.wikihow.com/monter-un-PC\">a</a>">>};
               (<<"https://fr.wikihow.com/monter-un-PC">>) -> {ok, howto_page(<<"Comment monter un PC">>)};
               (U) -> error({unexpected, U})
            end,
    {ok, G} = emquest_guide:find(<<"comment monter un PC ?">>,
                                 #{fetch => Fetch, deadline => now_ms() + 2000}),
    ?assertMatch(#{<<"kind">> := <<"howto">>, <<"name">> := <<"Comment monter un PC">>,
                   <<"site">> := <<"fr.wikihow.com">>,
                   <<"url">> := <<"https://fr.wikihow.com/monter-un-PC">>}, G),
    Asked = lists:sort([receive {wikihow, W} -> W after 500 -> none end || _ <- [1, 2]]),
    ?assertEqual([<<"assembler%20ordinateur">>, <<"monter%20pc">>], Asked).

%% wikiHow titles its articles in its own words: the synonym search answers
%% when the question's own results are about another task, and comes after
%% the question's own search when both answer.
find_howto_by_synonyms_test() ->
    Fetch = fun(<<"https://fr.wikihow.com/wikiHowTo?search=", Q/binary>>) ->
                    case Q of
                        <<"monter%20pc">> ->
                            {ok, <<"<a href=\"https://fr.wikihow.com/formater-un-PC\">f</a>">>};
                        <<"assembler%20ordinateur">> ->
                            {ok, <<"<a href=\"https://fr.wikihow.com/assembler-un-ordinateur\">a</a>">>}
                    end;
               (<<"https://fr.wikihow.com/formater-un-PC">>) -> {ok, howto_page(<<"Comment formater un PC">>)};
               (<<"https://fr.wikihow.com/assembler-un-ordinateur">>) ->
                    {ok, howto_page(<<"Comment assembler un ordinateur">>)}
            end,
    {ok, G} = emquest_guide:find(<<"comment monter un PC">>,
                                 #{fetch => Fetch, deadline => now_ms() + 2000}),
    ?assertEqual(<<"Comment assembler un ordinateur">>, maps:get(<<"name">>, G)),
    Both = fun(<<"https://fr.wikihow.com/wikiHowTo?search=monter%20pc">>) ->
                   timer:sleep(30),
                   {ok, <<"<a href=\"https://fr.wikihow.com/monter-un-PC\">a</a>">>};
              (<<"https://fr.wikihow.com/wikiHowTo?search=", _/binary>>) ->
                   {ok, <<"<a href=\"https://fr.wikihow.com/assembler-un-ordinateur\">a</a>">>};
              (<<"https://fr.wikihow.com/monter-un-PC">>) -> {ok, howto_page(<<"Comment monter un PC">>)};
              (<<"https://fr.wikihow.com/assembler-un-ordinateur">>) ->
                   {ok, howto_page(<<"Comment assembler un ordinateur">>)}
           end,
    {ok, G2} = emquest_guide:find(<<"comment monter un PC">>,
                                  #{fetch => Both, deadline => now_ms() + 2000}),
    ?assertEqual(<<"Comment monter un PC">>, maps:get(<<"name">>, G2)).

find_none_test() ->
    NoSite = fun(_) -> error end,
    ?assertEqual(none, emquest_guide:find(<<"recette tarte">>,
                                          #{fetch => NoSite, deadline => now_ms() + 500})),
    Empty = fun(_) -> {ok, <<"<html></html>">>} end,
    ?assertEqual(none, emquest_guide:find(<<"recette tarte">>,
                                          #{fetch => Empty, deadline => now_ms() + 500})),
    Raises = fun(_) -> error(boom) end,
    ?assertEqual(none, emquest_guide:find(<<"recette tarte">>,
                                          #{fetch => Raises, deadline => now_ms() + 500})).

%% Pages too slow for the deadline do not hold the answer back.
find_deadline_test() ->
    Slow = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
                   {ok, marmiton_links([<<"tarte_1">>])};
              (_) -> timer:sleep(3000), {ok, recipe_page(<<"tarte">>)}
           end,
    T0 = now_ms(),
    ?assertEqual(none, emquest_guide:find(<<"recette tarte">>,
                                          #{fetch => Slow, deadline => T0 + 300})),
    ?assert(now_ms() - T0 < 600).

%% Marmiton slower than the deadline, 750g answering: 750g's card, and the
%% caller gets it before its own deadline passes.
site_slow_test() ->
    Fetch = fun(<<"https://www.marmiton.org/", _/binary>>) -> timer:sleep(5000), error;
               (<<"https://www.750g.com/recherche/?q=", _/binary>>) ->
                    {ok, g750_links([<<"tarte-aux-fraises-r1">>])};
               (<<"https://www.750g.com/", _/binary>>) -> {ok, recipe_page(<<"Tarte aux fraises G">>)}
            end,
    T0 = now_ms(),
    Deadline = T0 + 1000,
    H = emquest_guide:start_with(fun() ->
                                     emquest_guide:find(<<"recette tarte aux fraises">>,
                                                        #{fetch => Fetch, deadline => Deadline})
                                 end),
    R = emquest_guide:await(H, Deadline),
    ?assert(now_ms() - T0 < 1300),
    ?assertMatch({ok, #{<<"name">> := <<"Tarte aux fraises G">>, <<"site">> := <<"www.750g.com">>}}, R),
    receive M -> error({stray, M}) after 0 -> ok end.

%% Both sites slow: no card, and await returns by its deadline.
both_slow_test() ->
    Fetch = fun(_) -> timer:sleep(5000), error end,
    T0 = now_ms(),
    Deadline = T0 + 400,
    H = emquest_guide:start_with(fun() ->
                                     emquest_guide:find(<<"recette tarte">>,
                                                        #{fetch => Fetch, deadline => Deadline})
                                 end),
    ?assertEqual(none, emquest_guide:await(H, Deadline)),
    ?assert(now_ms() - T0 < 700).

%% A worker that is stuck is killed at the deadline, and nothing arrives late.
await_kills_worker_test() ->
    {_, Pid} = H = emquest_guide:start_with(fun() -> timer:sleep(5000), none end),
    ?assertEqual(none, emquest_guide:await(H, now_ms() + 100)),
    timer:sleep(20),
    ?assertNot(is_process_alive(Pid)),
    receive M -> error({stray, M}) after 0 -> ok end.

await_result_test() ->
    Card = #{<<"name">> => <<"x">>},
    H = emquest_guide:start_with(fun() -> {ok, Card} end),
    ?assertEqual({ok, Card}, emquest_guide:await(H, now_ms() + 1000)),
    H2 = emquest_guide:start_with(fun() -> error(boom) end),
    ?assertEqual(none, emquest_guide:await(H2, now_ms() + 1000)).

%% --- fetch allow-list -------------------------------------------------------

allow_list_test() ->
    %% default bases: https on the two sites, www. optional
    ?assert(emquest_guide:allowed(<<"https://www.marmiton.org/recettes/recette_x_1.aspx">>)),
    ?assert(emquest_guide:allowed(<<"https://marmiton.org/recettes/recette_x_1.aspx">>)),
    ?assert(emquest_guide:allowed(<<"https://www.750g.com/x-r1.htm">>)),
    ?assert(emquest_guide:allowed(<<"https://fr.wikihow.com/assembler-un-ordinateur">>)),
    ?assertNot(emquest_guide:allowed(<<"http://fr.wikihow.com/assembler-un-ordinateur">>)),
    ?assertNot(emquest_guide:allowed(<<"https://fr.wikihow.com.evil.example/x">>)),
    ?assertNot(emquest_guide:allowed(<<"https://de.wikihow.com/x">>)),
    ?assert(emquest_guide:allowed(<<"https://fr.wikipedia.org/w/api.php?action=query">>)),
    ?assert(emquest_guide:allowed(<<"https://www.wikidata.org/w/api.php?action=wbgetentities">>)),
    ?assertNot(emquest_guide:allowed(<<"https://en.wikipedia.org/w/api.php">>)),
    ?assertNot(emquest_guide:allowed(<<"http://fr.wikipedia.org/w/api.php">>)),
    ?assertNot(emquest_guide:allowed(<<"https://fr.wikipedia.org.evil.example/w/api.php">>)),
    ?assertNot(emquest_guide:allowed(<<"http://www.marmiton.org/recettes/recette_x_1.aspx">>)),
    ?assertNot(emquest_guide:allowed(<<"https://evil.example/recettes/recette_x_1.aspx">>)),
    ?assertNot(emquest_guide:allowed(<<"https://www.marmiton.org.evil.example/x">>)),
    ?assertNot(emquest_guide:allowed(<<"https://www.marmiton.org@evil.example/x">>)),
    ?assertNot(emquest_guide:allowed(<<"https://www.marmiton.org:8443/x">>)),
    ?assertNot(emquest_guide:allowed(<<"ftp://www.marmiton.org/x">>)),
    ?assertNot(emquest_guide:allowed(<<"/recettes/relative">>)),
    ?assertNot(emquest_guide:allowed(<<"not a url">>)),
    %% a redirect target is checked like any url
    Redirect = uri_string:resolve(<<"//evil.example/x">>, <<"https://www.marmiton.org/a">>),
    ?assertNot(emquest_guide:allowed(Redirect)),
    ?assert(emquest_guide:allowed(uri_string:resolve(<<"/b">>, <<"https://www.marmiton.org/a">>))).

%% Tests point the bases at a local mock: http then allowed, on that host only.
allow_list_mock_test() ->
    With = fun(Body) ->
               application:set_env(emquest, guide_marmiton_url, "http://localhost:9999/search?aqt="),
               application:set_env(emquest, guide_750g_url, "http://localhost:9999/s?q="),
               try Body() after
                   application:unset_env(emquest, guide_marmiton_url),
                   application:unset_env(emquest, guide_750g_url)
               end
           end,
    With(fun() ->
             ?assert(emquest_guide:allowed(<<"http://localhost:9999/recettes/recette_x_1.aspx">>)),
             ?assertNot(emquest_guide:allowed(<<"http://localhost:9998/x">>)),
             ?assertNot(emquest_guide:allowed(<<"https://localhost:9999/x">>)),
             ?assertNot(emquest_guide:allowed(<<"https://www.marmiton.org/x">>)),
             ?assertEqual([<<"http://localhost:9999/recettes/recette_a_1.aspx">>],
                          emquest_guide:parse_marmiton(<<"<a href=\"/recettes/recette_a_1.aspx\">a</a>">>))
         end),
    ?assertNot(emquest_guide:allowed(<<"http://localhost:9999/x">>)).

%% The SEO suffix Marmiton appends to its titles is dropped.
seo_suffix_test() ->
    Name = fun(N) ->
               {ok, #{<<"name">> := R}} = emquest_guide:parse_recipe(recipe_page(N), ?URL),
               R
           end,
    ?assertEqual(<<"Boeuf Bourguignon rapide">>,
                 Name(<<"Boeuf Bourguignon rapide : la meilleure recette">>)),
    ?assertEqual(<<"Tarte">>, Name(<<"Tarte: La Meilleure Recette">>)),
    ?assertEqual(<<"Tarte aux fraises">>, Name(<<"Tarte aux fraises">>)).

%% Site and page fetchers die with the worker: a fetch that never returns is
%% not left running once await/2 has killed the worker.
fetchers_die_with_worker_test() ->
    Self = self(),
    Fetch = fun(_) -> Self ! {fetcher, self()}, receive never -> ok end end,
    Deadline = now_ms() + 300,
    H = emquest_guide:start_with(fun() ->
                                     emquest_guide:find(<<"recette tarte">>,
                                                        #{fetch => Fetch, deadline => Deadline})
                                 end),
    ?assertEqual(none, emquest_guide:await(H, Deadline)),
    Pids = collect_fetchers([]),
    ?assert(Pids =/= []),
    timer:sleep(200),
    ?assertEqual([], [P || P <- Pids, is_process_alive(P)]).

collect_fetchers(Acc) ->
    receive {fetcher, P} -> collect_fetchers([P | Acc]) after 0 -> Acc end.

%% --- fix round 1 -------------------------------------------------------------

%% "comment faire un X" without "recette": recipe sites and wikiHow are both
%% searched; a relevant recipe wins, else the tutorial.
find_ambiguous_howto_test() ->
    Fetch = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
                    {ok, marmiton_links([<<"noeud-de-boeuf_1">>])};
               (<<"https://www.750g.com/recherche/?q=", _/binary>>) -> {ok, <<>>};
               (<<"https://www.marmiton.org/recettes/recette_noeud-de-boeuf_1.aspx">>) ->
                    {ok, recipe_page(<<"Noeud de boeuf">>)};
               (<<"https://fr.wikihow.com/wikiHowTo?search=", _/binary>>) ->
                    {ok, <<"<a href=\"https://fr.wikihow.com/nouer-une-cravate\">a</a>"
                           "<a href=\"https://fr.wikihow.com/faire-un-noeud-de-cravate\">b</a>">>};
               (<<"https://fr.wikihow.com/faire-un-noeud-de-cravate">>) ->
                    {ok, howto_page(<<"Comment faire un noeud de cravate">>)};
               (_) -> error
            end,
    {ok, G} = emquest_guide:find(<<"comment faire un noeud de cravate">>,
                                 #{fetch => Fetch, deadline => now_ms() + 2000}),
    ?assertEqual(<<"howto">>, maps:get(<<"kind">>, G)),
    ?assertEqual(<<"Comment faire un noeud de cravate">>, maps:get(<<"name">>, G)).

find_ambiguous_recipe_test() ->
    Fetch = fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
                    {ok, marmiton_links([<<"crepes_1">>])};
               (<<"https://www.750g.com/recherche/?q=", _/binary>>) -> {ok, <<>>};
               (<<"https://www.marmiton.org/recettes/recette_crepes_1.aspx">>) ->
                    timer:sleep(40), {ok, recipe_page(<<"Crêpes"/utf8>>)};
               (<<"https://fr.wikihow.com/wikiHowTo?search=", _/binary>>) ->
                    {ok, <<"<a href=\"https://fr.wikihow.com/faire-des-crepes\">b</a>">>};
               (<<"https://fr.wikihow.com/faire-des-crepes">>) ->
                    {ok, howto_page(<<"Comment faire des crêpes"/utf8>>)};
               (_) -> error
            end,
    {ok, G} = emquest_guide:find(<<"comment faire des crêpes"/utf8>>,
                                 #{fetch => Fetch, deadline => now_ms() + 2000}),
    ?assertEqual(<<"recipe">>, maps:get(<<"kind">>, G)).

%% "recette" and "tuto" questions keep to their own sources.
find_unambiguous_test() ->
    Self = self(),
    Fetch = fun(U) -> Self ! {fetched, U}, error end,
    emquest_guide:find(<<"recette noeud de cravate">>, #{fetch => Fetch, deadline => now_ms() + 500}),
    emquest_guide:find(<<"tuto noeud de cravate">>, #{fetch => Fetch, deadline => now_ms() + 500}),
    Urls = collect_urls([]),
    ?assertEqual(2, length([U || <<"https://www.marmiton.org/", _/binary>> = U <- Urls])
                     + length([U || <<"https://www.750g.com/", _/binary>> = U <- Urls])),
    ?assertEqual(2, length([U || <<"https://fr.wikihow.com/", _/binary>> = U <- Urls])).

collect_urls(Acc) ->
    receive {fetched, U} -> collect_urls([U | Acc]) after 100 -> Acc end.

%% A trailing ": N étapes" / "en N étapes" is no part of a tutorial's name,
%% nor is Marmiton's suffix, with French typography (no-break spaces).
title_suffix_test() ->
    Name = fun(Json) ->
               {ok, #{<<"name">> := N}} =
                   emquest_guide:parse_howto(page(<<"{\"@type\":\"HowTo\",\"name\":\"", Json/binary,
                                                    "\",\"step\":[{\"text\":\"A.\"},{\"text\":\"B.\"}]}">>),
                                             ?URL),
               N
           end,
    ?assertEqual(<<"Comment installer Linux">>, Name(<<"Comment installer Linux: 13 étapes"/utf8>>)),
    ?assertEqual(<<"Comment installer Linux">>, Name(<<"Comment installer Linux : 5 Etapes">>)),
    ?assertEqual(<<"Comment installer Linux">>,
                 Name(<<"Comment installer Linux\x{A0}: 13 étapes"/utf8>>)),
    ?assertEqual(<<"Comment installer Linux">>,
                 Name(<<"Comment installer Linux\x{202F}:\x{A0}13 étapes"/utf8>>)),
    ?assertEqual(<<"Installer Linux">>, Name(<<"Installer Linux en 7 étapes"/utf8>>)),
    ?assertEqual(<<"Comment installer Linux">>,
                 Name(<<"Comment installer Linux (avec images)\x{A0}- wikiHow"/utf8>>)),
    ?assertEqual(<<"4 manières de nouer une cravate"/utf8>>,
                 Name(<<"4 manières de nouer une cravate"/utf8>>)),
    {ok, #{<<"name">> := R}} =
        emquest_guide:parse_recipe(recipe_page(<<"Tarte\x{A0}: la meilleure recette"/utf8>>), ?URL),
    ?assertEqual(<<"Tarte">>, R),
    {ok, #{<<"name">> := R2}} =
        emquest_guide:parse_recipe(recipe_page(<<"Tarte\x{202F}: la meilleure recette"/utf8>>), ?URL),
    ?assertEqual(<<"Tarte">>, R2).

%% "portable" in the title when the question does not say it: another task.
relevant_howto_qualifier_test() ->
    H = fun(Name) -> #{<<"kind">> => <<"howto">>, <<"name">> => Name,
                       <<"url">> => <<"https://x.fr/a">>} end,
    Pc = emquest_guide:topic(<<"comment monter un PC">>),
    ?assertNot(emquest_guide:relevant(H(<<"Comment monter votre propre ordinateur portable">>), Pc)),
    ?assert(emquest_guide:relevant(H(<<"Comment assembler un ordinateur">>), Pc)),
    ?assert(emquest_guide:relevant(H(<<"Comment monter votre propre ordinateur">>), Pc)),
    ?assert(emquest_guide:relevant(H(<<"Comment monter un PC portable">>),
                                   emquest_guide:topic(<<"comment monter un PC portable">>))).

%% --- fix round 2 -------------------------------------------------------------

%% Marmiton wins fast; 750g's site process traps exits (as a fetch may) and its
%% page fetchers block forever. Once find/2 has returned, or await/2 has killed
%% the worker, none of them lives on.
stuck_site_fetch() ->
    Self = self(),
    fun(<<"https://www.marmiton.org/recettes/recherche.aspx?aqt=", _/binary>>) ->
            {ok, marmiton_links([<<"tarte-aux-fraises_1">>])};
       (<<"https://www.marmiton.org/recettes/recette_", _/binary>>) ->
            {ok, recipe_page(<<"Tarte aux fraises">>)};
       (<<"https://www.750g.com/recherche/?q=", _/binary>>) ->
            process_flag(trap_exit, true),
            Self ! {fetcher, self()},
            {ok, g750_links([<<"tarte-aux-fraises-r1">>, <<"tarte-aux-fraises-r2">>])};
       (<<"https://www.750g.com/", _/binary>>) ->
            Self ! {fetcher, self()},
            receive never -> ok end
    end.

all_dead_soon(Pids) ->
    ?assert(length(Pids) >= 3),
    timer:sleep(200),
    ?assertEqual([], [P || P <- Pids, is_process_alive(P)]).

losing_site_dies_after_find_test() ->
    {ok, _} = emquest_guide:find(<<"recette tarte aux fraises">>,
                                 #{fetch => stuck_site_fetch(), deadline => now_ms() + 5000}),
    timer:sleep(50),
    all_dead_soon(collect_fetchers([])).

losing_site_dies_after_await_test() ->
    Deadline = now_ms() + 5000,
    Fetch = stuck_site_fetch(),
    H = emquest_guide:start_with(fun() ->
                                     {ok, C} = emquest_guide:find(<<"recette tarte aux fraises">>,
                                                                  #{fetch => Fetch,
                                                                    deadline => Deadline}),
                                     timer:sleep(5000), {ok, C}
                                 end),
    timer:sleep(300),
    ?assertEqual(none, emquest_guide:await(H, now_ms() + 100)),
    all_dead_soon(collect_fetchers([])).

