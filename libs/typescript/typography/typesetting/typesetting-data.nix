{
  fetchFromGitHub,
  fetchurl,
  lib,
  linkFarm,
}:

# --- [VALUES] ---------------------------------------------------------------------------

linkFarm "typesetting-data" {
  apple-mappings = linkFarm "apple-mappings" (
    lib.mapAttrs
      (
        script: hash:
        fetchurl {
          url = "https://www.unicode.org/Public/MAPPINGS/VENDORS/APPLE/${script}.TXT";
          inherit hash;
        }
      )
      {
        CENTEURO = "sha256-Xy4mKman0IMXVVg13MhEX0Zmko8T+EoZlRsZtC/gtiM=";
        CHINSIMP = "sha256-D2DTL8e08CasNlzOzhizAxwDvnITHvGe5RrlZoUYVeM=";
        CHINTRAD = "sha256-flQb+h13dLszyz3lWBArZeHE3Pdqy7/CY7Ioj02ZNWk=";
        CROATIAN = "sha256-zTtqeScWZN9+SpNXZpBpYbz8a/hcyLnIdzgaIgRM+E4=";
        CYRILLIC = "sha256-CSyn0P5YSz/eF2r08qF1zuuge0waHAtHLCAWpskur8w=";
        GREEK = "sha256-1Xs+BkSlTzM5bVPzymOoSD6WUm3g1ivh3NbrQDmaOY4=";
        ICELAND = "sha256-ObjSQr0JlaO58gUnPwmMH/m6tFBaITxOAxOnAOR/Js4=";
        JAPANESE = "sha256-oEQ0dPiN1WyN5SGJuMB8kJi3ejlmB6/kbtBf8eg1avQ=";
        KOREAN = "sha256-I6m7yVxdxmipRaasB/0ml9NTg2MS3zXjOY4K9MlG680=";
        ROMAN = "sha256-GOVxZFvolelVPtXIQuqPZfnF08nMtD5m4MM6Ey7Q1yE=";
        ROMANIAN = "sha256-oFQ24AUH51fouttdWCmFs8nXZbB2CcKurpAz3PoC9Do=";
        TURKISH = "sha256-r84Cfe+NsQjeBgenbxquAHh6Syx6RPaKNZ2QU8UKML8=";
      }
  );

  mathml-core = fetchFromGitHub {
    owner = "w3c";
    repo = "mathml-core";
    rev = "41fc7bb115190397debcdfe00512759cf9c354b2";
    hash = "sha256-XLJblz6ChxtQuM1lTwoA7lGDvpBcrtHkDQcHTy95DJU=";
  };

  tex-hyphen = fetchFromGitHub {
    owner = "hyphenation";
    repo = "tex-hyphen";
    rev = "5684c0f51c0b81133db2efbe60a408b4155a3ff5";
    hash = "sha256-R8oqS0YhmZYu1PgGOC1w7a3v14J/wFLcBB1t7+QKSrA=";
  };
}
