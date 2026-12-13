# ICC benchmark fixtures

These immutable, redistributable CC0 color profiles are kept small and local so the benchmark requires neither a host ColorSync installation nor network access at runtime. Both files are distributed unchanged.

| [INDEX] | [PROFILE]           | [SOURCE_PINNED_REVISION]                                                                                                                                                                       | [SHA_256]                                                          |
| :-----: | :------------------ | :--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | DisplayP3-v4.icc    | [Compact-ICC-Profiles, bdd84663061bc4ae95ca70decff54f581e27f702](https://github.com/saucecontrol/Compact-ICC-Profiles/blob/bdd84663061bc4ae95ca70decff54f581e27f702/profiles/DisplayP3-v4.icc) | `cb51de38e482ee974c0c76b9689e16aad04bad16e226fed2f30c842d15ff3a3d` |
|  [02]   | FOGRA39L_coated.icc | [colorprofiles, 80e3c6f3d896e76dbe37186fb4468db742f0f40f](https://github.com/norbusan/colorprofiles/blob/80e3c6f3d896e76dbe37186fb4468db742f0f40f/FOGRA39L_coated.icc)                         | `b35713ef7eff09349d4c3249e5f377736d06d8a2671c54712971a3546bf17c57` |

The coated CMYK profile was generated using colord from [FOGRA39L characterization data](https://github.com/norbusan/colorprofiles/blob/80e3c6f3d896e76dbe37186fb4468db742f0f40f/FOGRA39L_coated.iccprofile.xml) and contains both forward and reverse colorimetric lookup tables. Fogra is the source of the characterization data. See the [upstream rights statement](https://ctan.org/tex-archive/support/colorprofiles) and [CC0 legal code](https://creativecommons.org/publicdomain/zero/1.0/legalcode).

Proofing reference samples in the suite were independently evaluated with LittleCMS 2.19 in 8-bit RGB and CMYK, relative-colorimetric intent in both directions.
