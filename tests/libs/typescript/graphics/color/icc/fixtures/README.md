# [ICC_FIXTURES]

FOGRA39L_coated.icc is an unchanged CC0 profile of a coated press, kept here so the suite reads neither the network nor the host's profiles.

| [INDEX] | [PROFILE]           | [SOURCE]                                  | [SHA_256]                                                          |
| :-----: | :------------------ | :---------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | FOGRA39L_coated.icc | [colorprofiles `80e3c6f`][fogra]          | `b35713ef7eff09349d4c3249e5f377736d06d8a2671c54712971a3546bf17c57` |

[fogra]: https://github.com/norbusan/colorprofiles/blob/80e3c6f3d896e76dbe37186fb4468db742f0f40f/FOGRA39L_coated.icc

`colord` generated the coated CMYK profile from [FOGRA39L characterization data](https://github.com/norbusan/colorprofiles/blob/80e3c6f3d896e76dbe37186fb4468db742f0f40f/FOGRA39L_coated.iccprofile.xml), and the profile holds forward and reverse colorimetric lookup tables. Fogra supplies the characterization data. See [upstream rights statement](https://ctan.org/tex-archive/support/colorprofiles) and [CC0 legal code](https://creativecommons.org/publicdomain/zero/1.0/legalcode).

Reference proofs in `transform.test.ts` come from an independent evaluation with LittleCMS 2.19 in 8-bit RGB and CMYK, relative-colorimetric intent in both directions.
