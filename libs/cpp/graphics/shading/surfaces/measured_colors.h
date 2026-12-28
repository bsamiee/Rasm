#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "substances.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_measured_color {
    packed_float3 mean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diffuse color, linear Rec.709");
    packed_float3 deviation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation between the measured samples, 0 for one sample");
} metal_measured_color;

static_assert(sizeof(metal_measured_color) == 24U && alignof(metal_measured_color) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

PRESET metal_measured_color color_construction_concrete SOURCE(
    "ECOSTRESS, 5 samples: 0598uuucnc, 0092uuu_cnc, 0397uuucnc, 0424uuucnc, 0432uuucnc") = {.mean = {0.3412F, 0.296F, 0.2452F}, .deviation = {0.024F, 0.0453F, 0.0521F}};
PRESET metal_measured_color color_asphaltic_concrete SOURCE(
    "ECOSTRESS manmade.concrete.pavingconcrete.solid.all.0425uuuasp.jhu.becknic") = {.mean = {0.2198F, 0.1744F, 0.1343F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_red_smooth_faced_brick SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0097uuubrk.jhu.becknic") = {.mean = {0.2251F, 0.1318F, 0.1001F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_weathered_red_brick SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0412uuubrk.jhu.becknic") = {.mean = {0.206F, 0.0651F, 0.0325F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_bare_red_brick SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0413uuubrk.jhu.becknic") = {.mean = {0.2114F, 0.0705F, 0.0376F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_ashen_cinders SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.cinder.solid.all.0101uuucin.jhu.becknic") = {.mean = {0.044F, 0.0408F, 0.0368F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_plate_window_glass SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.glas.solid.all.0796uuugls.jhu.becknic") = {.mean = {0.1061F, 0.1144F, 0.118F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_white_marble SOURCE("ECOSTRESS, 2 samples: 0722uuumbl, marble6") = {.mean = {0.8291F, 0.8083F, 0.7372F}, .deviation = {0.0018F, 0.0303F, 0.0879F}};
PRESET metal_measured_color color_olive_green_gloss_paint SOURCE("ECOSTRESS, 2 samples: 0385uuupnt, 0386uuupnt") = {.mean = {0.0988F, 0.1934F, 0.1011F}, .deviation = {0.0008F, 0.0013F, 0.0007F}};
PRESET metal_measured_color color_black_gloss_paint SOURCE("ECOSTRESS, 3 samples: 0402uuupnt, 0403uuupnt, 0405uuupnt") = {.mean = {0.038F, 0.0395F, 0.0381F}, .deviation = {0.003F, 0.0033F, 0.0056F}};
PRESET metal_measured_color color_black_paint SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.paint.solid.all.0406uuupnt.jhu.becknic") = {.mean = {0.0356F, 0.0358F, 0.0335F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_olive_green_paint SOURCE("ECOSTRESS, 2 samples: 0407uuupnt, 0408uuupnt") = {.mean = {0.0981F, 0.195F, 0.1041F}, .deviation = {0.0041F, 0.0053F, 0.0038F}};
PRESET metal_measured_color color_pine_wood SOURCE("ECOSTRESS, 2 samples: 0404uuuwod, 0410uuuwod") = {.mean = {0.7232F, 0.4634F, 0.2153F}, .deviation = {0.038F, 0.0203F, 0.0032F}};
PRESET metal_measured_color color_construction_asphalt SOURCE(
    "ECOSTRESS, 3 samples: 0095uuuasp, 0096uuuasp, 0674uuuasp") = {.mean = {0.0842F, 0.0724F, 0.0587F}, .deviation = {0.0046F, 0.0026F, 0.0097F}};
PRESET metal_measured_color color_construction_tar SOURCE("ECOSTRESS, 2 samples: 0099uuutar, 0100uuutar") = {.mean = {0.0596F, 0.0622F, 0.0654F}, .deviation = {0.0143F, 0.0153F, 0.019F}};
PRESET metal_measured_color color_aluminum SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0384uuualm.jhu.becknic") = {.mean = {0.5275F, 0.4961F, 0.4418F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_galvanized_steel_rusted SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0525uuustla.jhu.becknic") = {.mean = {0.092F, 0.0356F, 0.0213F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_galvanized_steel SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0525uuustlb.jhu.becknic") = {.mean = {0.2821F, 0.3034F, 0.2973F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_galvanized_steel_oxidized SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0526uuustla.jhu.becknic") = {.mean = {0.2364F, 0.2642F, 0.2841F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_copper_tarnished SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0681uuucop.jhu.becknic") = {.mean = {0.178F, 0.1531F, 0.12F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_copper_bare SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0682uuucop.jhu.becknic") = {.mean = {0.3865F, 0.1525F, 0.0566F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_copper_green SOURCE(
    "ECOSTRESS manmade.roofingmaterial.metal.solid.all.0692uuucop.jhu.becknic") = {.mean = {0.2944F, 0.4096F, 0.3211F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_black_tar_paper SOURCE("ECOSTRESS, 2 samples: 0522uuutar, 0523uuutar") = {.mean = {0.0343F, 0.0334F, 0.0326F}, .deviation = {0.0107F, 0.0119F, 0.0132F}};
PRESET metal_measured_color color_asphalt_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.roofingshingle.solid.all.0490uuuasp.jhu.becknic") = {.mean = {0.3077F, 0.3013F, 0.2859F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_white_rubberized_coating SOURCE(
    "ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0795uuurbr.jhu.becknic") = {.mean = {0.5642F, 0.511F, 0.4134F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_black_rubber SOURCE(
    "ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0833uuurbr.jhu.becknic") = {.mean = {0.0633F, 0.0622F, 0.0596F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_white_fiberglass_rubber SOURCE(
    "ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0834uuurbr.jhu.becknic") = {.mean = {0.6969F, 0.6529F, 0.5633F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_asphalt_roofing_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0597uuuasp.jhu.becknic") = {.mean = {0.2966F, 0.275F, 0.2411F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_reddish_asphalt_roofing_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0672uuuasp.jhu.becknic") = {.mean = {0.0601F, 0.0382F, 0.0311F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_slate_stone_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0680uuusto.jhu.becknic") = {.mean = {0.184F, 0.17F, 0.1591F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_reddish_asphalt_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0683uuuasp.jhu.becknic") = {.mean = {0.1997F, 0.0719F, 0.0545F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_terra_cotta_tiles SOURCE(
    "ECOSTRESS manmade.roofingmaterial.tile.solid.all.0484uuupot.jhu.becknic") = {.mean = {0.147F, 0.1098F, 0.085F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_abies_concolor_bark SOURCE("ECOSTRESS, 2 samples: vh311, vh315") = {.mean = {0.1305F, 0.1017F, 0.0736F}, .deviation = {0.0457F, 0.032F, 0.022F}};
PRESET metal_measured_color color_acer_rubrum_bark SOURCE("ECOSTRESS, 2 samples: acru-1-81, acru-2-82") = {.mean = {0.1804F, 0.1555F, 0.1128F}, .deviation = {0.0767F, 0.064F, 0.0525F}};
PRESET metal_measured_color color_betula_papyrifera_bark SOURCE("ECOSTRESS, 2 samples: bepa-1-85, bepa-2-86") = {.mean = {0.5454F, 0.4993F, 0.4323F}, .deviation = {0.0054F, 0.0051F, 0.0131F}};
PRESET metal_measured_color color_calocedrus_decurrens_bark SOURCE("ECOSTRESS, 2 samples: vh312, vh316") = {.mean = {0.2686F, 0.1935F, 0.1424F}, .deviation = {0.01F, 0.0092F, 0.0142F}};
PRESET metal_measured_color color_pinus_coulteri_bark SOURCE("ECOSTRESS, 3 samples: vh342, vh343, vh344") = {.mean = {0.0984F, 0.0777F, 0.0568F}, .deviation = {0.0207F, 0.0123F, 0.0027F}};
PRESET metal_measured_color color_pinus_lambertiana_bark SOURCE(
    "ECOSTRESS nonphotosyntheticvegetation.bark.pinus.lambertiana.vswir.vh317.ucsb.asd") = {.mean = {0.1261F, 0.092F, 0.0717F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_pinus_ponderosa_bark SOURCE("ECOSTRESS, 2 samples: vh313, vh314") = {.mean = {0.2258F, 0.1938F, 0.1666F}, .deviation = {0.0551F, 0.0421F, 0.0342F}};
PRESET metal_measured_color color_pinus_strobus_bark SOURCE("ECOSTRESS, 2 samples: pist-1-83, pist-2-84") = {.mean = {0.1348F, 0.0924F, 0.0693F}, .deviation = {0.0062F, 0.0134F, 0.0139F}};
PRESET metal_measured_color color_quercus_rubra_bark SOURCE("ECOSTRESS, 2 samples: quru-1-79, quru-2-80") = {.mean = {0.0982F, 0.0848F, 0.0594F}, .deviation = {0.0293F, 0.0296F, 0.0288F}};
PRESET metal_measured_color color_rhyolite SOURCE(
    "ECOSTRESS, 24 samples: ap-936-10, ap-936-185, ap-936-186, ap-936-193b, ap-936-194, ap-937-100, ap-937-168, ap-937-182, ap-937-200, ap-938-226, ap-938-90, ap-938-91, ap-938-93, ap-939-212b, "
    "ap-939-214, ap-939-220a, ap-939-221, ap-939-223, ap-960-134, ap-961-149, ap-980-121, ap-981-175, ap-981-176, rhyolite_h1") = {
    .mean = {0.395F, 0.3157F, 0.2288F}, .deviation = {0.1349F, 0.1309F, 0.1126F}
};
PRESET metal_measured_color color_aplite SOURCE("ECOSTRESS rock.igneous.felsic.solid.all.aplite_h1.jhu.becknic") = {.mean = {0.5127F, 0.4891F, 0.423F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_altered_volcanic_tuff SOURCE(
    "ECOSTRESS, 8 samples: cup1, cup2, cup3, cup4, cup5, cup6, cup7, cup8") = {.mean = {0.4187F, 0.3454F, 0.2812F}, .deviation = {0.0869F, 0.1023F, 0.0928F}};
PRESET metal_measured_color color_alkalic_granite SOURCE("ECOSTRESS rock.igneous.felsic.solid.all.granite_h1.jhu.becknic") = {.mean = {0.1679F, 0.1708F, 0.1517F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_granite SOURCE("ECOSTRESS, 3 samples: granite_h2, granite_h3, granite_h5") = {.mean = {0.2725F, 0.2238F, 0.1876F}, .deviation = {0.0584F, 0.0443F, 0.0455F}};
PRESET metal_measured_color color_augite_hypersthene_andesite SOURCE(
    "ECOSTRESS, 2 samples: andesite_h1, andesite_h2") = {.mean = {0.1426F, 0.1414F, 0.1332F}, .deviation = {0.1037F, 0.1042F, 0.1004F}};
PRESET metal_measured_color color_basaltic_andesite SOURCE(
    "ECOSTRESS rock.igneous.intermediate.solid.all.andesite_h4.jhu.becknic") = {.mean = {0.1138F, 0.1061F, 0.0948F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_diorite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.diorite_h1.jhu.becknic") = {.mean = {0.1059F, 0.1162F, 0.1079F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_granodiorite SOURCE("ECOSTRESS, 2 samples: granodior_h1, granodior_h2") = {.mean = {0.1489F, 0.146F, 0.1288F}, .deviation = {0.0479F, 0.0537F, 0.0568F}};
PRESET metal_measured_color color_monzonite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.monzonite_h1.jhu.becknic") = {.mean = {0.2966F, 0.2792F, 0.2303F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_rhyolitic_obsidian SOURCE(
    "ECOSTRESS rock.igneous.intermediate.solid.all.obsidian_h1.jhu.becknic") = {.mean = {0.0518F, 0.0514F, 0.0577F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_quartz_monzonite SOURCE(
    "ECOSTRESS rock.igneous.intermediate.solid.all.qmonzonite_h1.jhu.becknic") = {.mean = {0.3267F, 0.2767F, 0.1939F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_alkalic_syenite SOURCE(
    "ECOSTRESS rock.igneous.intermediate.solid.all.syenite_h1.jhu.becknic") = {.mean = {0.1561F, 0.1457F, 0.1211F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_nepheline_syenite SOURCE(
    "ECOSTRESS rock.igneous.intermediate.solid.all.syenite_h2.jhu.becknic") = {.mean = {0.3925F, 0.3858F, 0.3438F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_tonalite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.tonalite_h1.jhu.becknic") = {.mean = {0.2452F, 0.2483F, 0.2246F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_anorthosite SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.anorthos_h1.jhu.becknic") = {.mean = {0.1602F, 0.1694F, 0.1592F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_basalt SOURCE("ECOSTRESS, 24 samples: basalt_7, basalt_h1, basalt_h10, basalt_h2, basalt_h5, basalt_h9, me10b, me11a, me13, me13a, me14b, me15a, me16b, me17, me24, "
                                                "me28, me28b, me3, me41, me5, me64, me67, me69, mewy9") = {.mean = {0.1432F, 0.1304F, 0.1156F}, .deviation = {0.0728F, 0.0616F, 0.0517F}};
PRESET metal_measured_color color_unaltered_volcanic_tuff SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.cup9.usgs.perknic") = {.mean = {0.1739F, 0.1231F, 0.095F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_diabase SOURCE("ECOSTRESS, 2 samples: diabase_h1, diabase_h2") = {.mean = {0.1691F, 0.1696F, 0.1569F}, .deviation = {0.0188F, 0.017F, 0.0162F}};
PRESET metal_measured_color color_gabbro SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.gabbro_h1.jhu.becknic") = {.mean = {0.1055F, 0.1048F, 0.0953F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_lamprophyre SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.lamproph_h1.jhu.becknic") = {.mean = {0.0849F, 0.0842F, 0.081F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_basanite SOURCE("ECOSTRESS, 2 samples: mewy327, mewy327b") = {.mean = {0.1109F, 0.119F, 0.1285F}, .deviation = {0.0018F, 0.0006F, 0.0011F}};
PRESET metal_measured_color color_alkali_basalt SOURCE("ECOSTRESS, 2 samples: mewy366, mewy410a") = {.mean = {0.2205F, 0.2207F, 0.2171F}, .deviation = {0.075F, 0.0609F, 0.0408F}};
PRESET metal_measured_color color_norite SOURCE("ECOSTRESS, 2 samples: norite_h1, norite_h2") = {.mean = {0.1956F, 0.1975F, 0.185F}, .deviation = {0.1305F, 0.1352F, 0.1389F}};
PRESET metal_measured_color color_chloritic_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss1.jhu.becknic") = {.mean = {0.3328F, 0.4155F, 0.3378F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_garnet_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss2.jhu.becknic") = {.mean = {0.2204F, 0.2078F, 0.1875F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_felsitic_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss3.jhu.becknic") = {.mean = {0.35F, 0.2779F, 0.2168F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_syenite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss4.jhu.becknic") = {.mean = {0.233F, 0.2235F, 0.1968F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_albite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss5.jhu.becknic") = {.mean = {0.4966F, 0.51F, 0.4308F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_hornblende_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss6.jhu.becknic") = {.mean = {0.0642F, 0.0671F, 0.0636F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_diorite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss7.jhu.becknic") = {.mean = {0.0826F, 0.0944F, 0.05F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_augen_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss8.jhu.becknic") = {.mean = {0.2186F, 0.2059F, 0.1689F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_dolomitic_marble SOURCE("ECOSTRESS, 2 samples: marble1, marble4") = {.mean = {0.5218F, 0.5303F, 0.5112F}, .deviation = {0.2418F, 0.2336F, 0.2041F}};
PRESET metal_measured_color color_serpentine_marble SOURCE("ECOSTRESS, 2 samples: marble2, marble5") = {.mean = {0.5696F, 0.5594F, 0.4054F}, .deviation = {0.3094F, 0.2747F, 0.0545F}};
PRESET metal_measured_color color_marble SOURCE("ECOSTRESS rock.metamorphic.marble.coarse.all.marble3.jhu.becknic") = {.mean = {0.8879F, 0.8619F, 0.797F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_pink_marble SOURCE("ECOSTRESS rock.metamorphic.marble.coarse.all.marble7.jhu.becknic") = {.mean = {0.5954F, 0.4464F, 0.3608F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_purple_quartzite SOURCE(
    "ECOSTRESS rock.metamorphic.quartzite.coarse.all.qrtzit4.jhu.becknic") = {.mean = {0.4957F, 0.3873F, 0.3384F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_gray_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qrtzit5.jhu.becknic") = {.mean = {0.4824F, 0.4018F, 0.3206F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_red_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite1.jhu.becknic") = {.mean = {0.3104F, 0.1245F, 0.0682F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_green_quartzite SOURCE(
    "ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite2.jhu.becknic") = {.mean = {0.4972F, 0.5716F, 0.4804F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_pink_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite3.jhu.becknic") = {.mean = {0.313F, 0.142F, 0.1041F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.solid.all.ap-958-111.usgs.perknic") = {.mean = {0.2821F, 0.2581F, 0.2336F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_green_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist1.jhu.becknic") = {.mean = {0.3145F, 0.3153F, 0.1967F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_graphite_schist SOURCE("ECOSTRESS, 2 samples: schist10, schist5") = {.mean = {0.0905F, 0.088F, 0.0827F}, .deviation = {0.0148F, 0.0133F, 0.0104F}};
PRESET metal_measured_color color_hornblende_schist SOURCE("ECOSTRESS, 2 samples: schist2, schist9") = {.mean = {0.1052F, 0.1103F, 0.0971F}, .deviation = {0.0347F, 0.0376F, 0.0354F}};
PRESET metal_measured_color color_mica_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist3.jhu.becknic") = {.mean = {0.1721F, 0.1559F, 0.1277F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_tourmaline_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist4.jhu.becknic") = {.mean = {0.1384F, 0.1103F, 0.0807F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_tremolite_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist6.jhu.becknic") = {.mean = {0.7886F, 0.7778F, 0.7037F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_chlorite_schist SOURCE("ECOSTRESS, 2 samples: schist7, ap-961-197") = {.mean = {0.1481F, 0.16F, 0.1605F}, .deviation = {0.0324F, 0.0313F, 0.0664F}};
PRESET metal_measured_color color_anthophyllite_mica_schist SOURCE(
    "ECOSTRESS rock.metamorphic.schist.coarse.all.schist8.jhu.becknic") = {.mean = {0.1061F, 0.0834F, 0.0645F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_biotite_schist SOURCE("ECOSTRESS rock.metamorphic.schist.solid.all.ap-938-95.usgs.perknic") = {.mean = {0.1146F, 0.0779F, 0.0488F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_gray_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate1.jhu.becknic") = {.mean = {0.186F, 0.1963F, 0.1846F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_green_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate2.jhu.becknic") = {.mean = {0.1281F, 0.1401F, 0.1364F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_chiastolic_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate3.jhu.becknic") = {.mean = {0.0847F, 0.0867F, 0.0844F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_fossiliferous_limestone SOURCE(
    "ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_1.jhu.becknic") = {.mean = {0.3861F, 0.3123F, 0.2202F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_dolomitic_limestone SOURCE(
    "ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_2.jhu.becknic") = {.mean = {0.6496F, 0.5497F, 0.3904F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_3.jhu.becknic") = {.mean = {0.1271F, 0.1301F, 0.125F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_oolitic_limestone SOURCE("ECOSTRESS, 2 samples: limestone_4, limestone_7") = {.mean = {0.2311F, 0.1734F, 0.119F}, .deviation = {0.0683F, 0.0245F, 0.0081F}};
PRESET metal_measured_color color_lithographic_limestone SOURCE(
    "ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_5.jhu.becknic") = {.mean = {0.6519F, 0.5331F, 0.3849F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_argillaceous_limestone SOURCE(
    "ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_6.jhu.becknic") = {.mean = {0.4194F, 0.363F, 0.2924F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_greywacke_sandstone SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.greywacke_1.jhu.becknic") = {.mean = {0.0945F, 0.091F, 0.0755F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_arkosic_sandstone SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_1.jhu.becknic") = {.mean = {0.4382F, 0.342F, 0.2225F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_glauconitic_sandstone SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_2.jhu.becknic") = {.mean = {0.1661F, 0.1569F, 0.1048F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_sandstone_micaceous_red SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_3.jhu.becknic") = {.mean = {0.1509F, 0.0686F, 0.0421F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_ferruginous_sandstone SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_4.jhu.becknic") = {.mean = {0.1703F, 0.112F, 0.0842F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_purple_banded_sandstone SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_6.jhu.becknic") = {.mean = {0.408F, 0.3408F, 0.253F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_sandstone_red SOURCE(
    "ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_7.jhu.becknic") = {.mean = {0.375F, 0.1424F, 0.074F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_shale_arenaceous SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_1.jhu.becknic") = {.mean = {0.2254F, 0.2014F, 0.1787F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_shale_phosphatic SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_2.jhu.becknic") = {.mean = {0.133F, 0.1177F, 0.0922F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_shale_calcareous SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_3.jhu.becknic") = {.mean = {0.3097F, 0.2878F, 0.2545F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_black_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_4.jhu.becknic") = {.mean = {0.0814F, 0.0707F, 0.053F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_illite_bearing_shale SOURCE(
    "ECOSTRESS rock.sedimentary.shale.coarse.all.shale_5.jhu.becknic") = {.mean = {0.1562F, 0.1768F, 0.1643F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_carbonaceous_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_6.jhu.becknic") = {.mean = {0.0837F, 0.0756F, 0.0604F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_argillaceous_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_7.jhu.becknic") = {.mean = {0.1485F, 0.1362F, 0.1141F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_phosphorite SOURCE(
    "ECOSTRESS, 7 samples: phop002, phop004, phop005, phop008, phop009, phop011, phop02a") = {.mean = {0.2714F, 0.222F, 0.1761F}, .deviation = {0.1077F, 0.0987F, 0.0832F}};
PRESET metal_measured_color color_travertine SOURCE(
    "ECOSTRESS rock.sedimentary.travertine.coarse.all.travertine_1.jhu.becknic") = {.mean = {0.3961F, 0.2072F, 0.1209F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_ice SOURCE("ECOSTRESS water.ice.none.solid.all.ice_dat_.jhu.becknic") = {.mean = {0.0178F, 0.0181F, 0.0186F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_coarse_granular_snow SOURCE(
    "ECOSTRESS water.snow.coarsegranular.coarse.all.coarse_snw_.jhu.becknic") = {.mean = {0.9524F, 0.9738F, 0.9778F}, .deviation = {0.0F, 0.0F, 0.0F}};
PRESET metal_measured_color color_tap_water SOURCE("ECOSTRESS water.tapwater.none.liquid.all.tapwater.jhu.becknic") = {.mean = {0.0267F, 0.0268F, 0.0286F}, .deviation = {0.0F, 0.0F, 0.0F}};

#endif
