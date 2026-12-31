#pragma once

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __cplusplus
#define SDK_CLASS(Name) class Name
#else
#define SDK_CLASS(Name) typedef struct Name Name
#endif

SDK_CLASS(CRhRdkContent);
SDK_CLASS(CRhinoDisplayPipeline);
SDK_CLASS(CRhinoFileWriteOptions);
SDK_CLASS(CRhinoGet);
SDK_CLASS(CRhinoGetPoint);
SDK_CLASS(CRhinoHistory);
SDK_CLASS(CRhinoObject);
SDK_CLASS(CRhinoPrintInfo);
SDK_CLASS(CRhinoViewport);
SDK_CLASS(DisplayAttrsMgrListDesc);
SDK_CLASS(IRhRdkPostEffectPipeline);
SDK_CLASS(ON_3dmObjectAttributes);
SDK_CLASS(ON_3dmView);
SDK_CLASS(ON_Decal);
SDK_CLASS(ON_DimStyle);
SDK_CLASS(ON_Font);
SDK_CLASS(ON_Geometry);
SDK_CLASS(ON_Layer);
SDK_CLASS(ON_Light);
SDK_CLASS(ON_Linetype);
SDK_CLASS(ON_Material);
SDK_CLASS(ON_Mesh);
SDK_CLASS(ON_MeshParameters);
SDK_CLASS(ON_Object);
SDK_CLASS(ON_PostEffects);
SDK_CLASS(ON_SpaceMorph);
SDK_CLASS(ON_TextureMapping);
SDK_CLASS(ON_Viewport);

#undef SDK_CLASS
