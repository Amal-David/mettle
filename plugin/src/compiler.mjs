import {compileEasing,trackPlacement,styleCoverage,manualCoverage,MOTION_SUPPORT} from './motion.mjs';
/** Deterministic Figma snapshot -> native scene compiler. Zero runtime dependencies.
 * Kept separate from the Figma host so source semantics can be unit-tested in Node.
 * Matrices are column-vector affine; times are seconds; source geometry is never traced.
 */
export const IDENTITY = Object.freeze({ a:1,b:0,c:0,d:1,tx:0,ty:0 });
const rgba = (r=1,g=1,b=1,a=1) => ({r,g,b,a});
const point = (x=0,y=0) => ({x,y});
const json = x => JSON.parse(JSON.stringify(x));
const equal = (a,b) => JSON.stringify(a) === JSON.stringify(b);
const finite = x => typeof x === 'number' && Number.isFinite(x);
const clamp = x => Math.min(1,Math.max(0,x));
export function affine(t) {
  if (!Array.isArray(t) || t.length !== 2 || t.some(row => !Array.isArray(row) || row.length !== 3 || !row.every(finite))) {
    throw new Error('Expected a finite Figma 2×3 transform');
  }
  return {a:t[0][0],b:t[1][0],c:t[0][1],d:t[1][1],tx:t[0][2],ty:t[1][2]};
}
export function multiply(l,r) {
  return {a:l.a*r.a+l.c*r.b,b:l.b*r.a+l.d*r.b,c:l.a*r.c+l.c*r.d,d:l.b*r.c+l.d*r.d,
    tx:l.a*r.tx+l.c*r.ty+l.tx,ty:l.b*r.tx+l.d*r.ty+l.ty};
}
export function inverse(t) {
  const det=t.a*t.d-t.b*t.c;
  if (!finite(det) || Math.abs(det)<1e-12) throw new Error('Singular source transform');
  return {a:t.d/det,b:-t.b/det,c:-t.c/det,d:t.a/det,tx:(t.c*t.ty-t.d*t.tx)/det,ty:(t.b*t.tx-t.a*t.ty)/det};
}
function value(v) {
  if (v?.type==='FLOAT' && finite(v.value)) return [v.value];
  if (v?.type==='COLOR' && ['r','g','b','a'].every(k=>finite(v.value?.[k]))) return ['r','g','b','a'].map(k=>v.value[k]);
  if (v?.type==='VECTOR' && finite(v.value?.x) && finite(v.value?.y)) return [v.value.x,v.value.y];
  throw new Error(`Unsupported or unresolved keyframe value ${v?.type}`);
}
export const easing = compileEasing;

/** Maps the layer's unit box to the picture's unit box, for every Figma scale mode. */
function imageTransform(p,image,size) {
  if(p.scaleMode==='CROP') return affine(p.imageTransform);
  const turn=((p.rotation??0)%360+360)%360,sideways=turn%180===90;
  const w=sideways?image.height:image.width,h=sideways?image.width:image.height;
  const scale=p.scaleMode==='TILE'?p.scalingFactor:p.scaleMode==='FIT'?Math.min(size.x/w,size.y/h):Math.max(size.x/w,size.y/h);
  if(!['FILL','FIT','TILE'].includes(p.scaleMode)||turn%90||!finite(scale)||scale<=0) return null;
  const x=size.x/(w*scale),y=size.y/(h*scale),tile=p.scaleMode==='TILE';
  const placed={a:x,b:0,c:0,d:y,tx:tile?0:(1-x)/2,ty:tile?0:(1-y)/2};
  const unturn={0:IDENTITY,90:{a:0,b:-1,c:1,d:0,tx:0,ty:1},180:{a:-1,b:0,c:0,d:-1,tx:1,ty:1},270:{a:0,b:1,c:-1,d:0,tx:1,ty:0}}[turn];
  return multiply(unturn,placed);
}
function covers(t) {
  return [[0,0],[1,0],[0,1],[1,1]].every(([x,y])=>[t.a*x+t.c*y+t.tx,t.b*x+t.d*y+t.ty].every(v=>v>-1e-6&&v<1+1e-6));
}
function imagePaint(p,report,node,size,role,context) {
  const fail=(code,message)=>{report('error',code,node,message);return null;};
  if(role!=='fills') return fail('IMAGE_STROKE','Image strokes are not implemented.');
  if(Object.values(p.filters??{}).some(Boolean)) return fail('IMAGE_ADJUSTMENTS','Image adjustments such as exposure and contrast are not implemented.');
  // Outlines made from a copy have another size than the text box Figma places the picture in.
  if(node.outlinedText) return fail('IMAGE_TEXT','An image fill on text that had to be flattened is not implemented.');
  const image=context.images[p.imageHash];
  if(!image) {
    // Capture has already said why when it tried and failed to read this picture.
    if(!node.captureDiagnostics?.some(d=>d.code?.startsWith('IMAGE_'))) fail('IMAGE_UNAVAILABLE','This fill has no image, or the image was not captured.');
    return null;
  }
  if(!size.x||!size.y) return null;
  const transform=imageTransform(p,image,size);
  if(!transform) return fail('IMAGE_PLACEMENT',`Image scale mode ${p.scaleMode} has missing or unsupported values.`);
  const repeats=p.scaleMode==='TILE';
  // Figma casts and masks with the whole box here (vector masks always do), but paints and knocks out only the picture.
  if(image.opaque&&!repeats&&!covers(transform)) {
    if(context.masking) return fail('MASK_IMAGE','A mask with a photo that leaves part of its layer empty is not implemented.');
    if(context.casting) return fail('IMAGE_SHADOW','A shadow on a photo that leaves part of its layer empty is not implemented.');
  }
  context.used.add(p.imageHash);
  return {kind:'image',color:rgba(),opacity:p.opacity??1,transform,stops:[],image:p.imageHash,...(repeats?{repeats}:{})};
}
function paint(p,report,node,size,role,context) {
  if (p.visible===false) return null;
  if (p.type==='SOLID') return {kind:'solid',color:rgba(p.color.r,p.color.g,p.color.b),opacity:p.opacity??1,transform:IDENTITY,stops:[]};
  if (['GRADIENT_LINEAR','GRADIENT_RADIAL'].includes(p.type)) {
    if (!Array.isArray(p.gradientStops) || p.gradientStops.length<2 || p.gradientStops.length>64) {
      report('error','GRADIENT_STOPS',node,'Expected 2...64 gradient stops.');return null;
    }
    return {kind:p.type==='GRADIENT_LINEAR'?'linear':'radial',color:rgba(),opacity:p.opacity??1,
      transform:affine(p.gradientTransform),stops:json(p.gradientStops).map(s=>({position:s.position,color:s.color}))};
  }
  if (p.type==='IMAGE') return imagePaint(p,report,node,size,role,context);
  report('error','UNSUPPORTED_PAINT',node,`${p.type} paint needs a native implementation. No raster substitute was made.`);return null;
}
function paths(source,report,node) {
  const result=[];
  for (const p of source??[]) {
    if (!['NONZERO','EVENODD'].includes(p.windingRule)) {
      report('error','PATH_WINDING',node,`Unsupported winding ${p.windingRule}.`);continue;
    }
    if (typeof p.data!=='string' || p.data.length>2_000_000) {
      report('error','PATH_DATA',node,'Missing or excessive path data.');continue;
    }
    result.push({data:p.data,windingRule:p.windingRule});
  }
  return result;
}
function drawings(geometry,paints,size,transform,role,report,node,context) {
  if (paints==='MIXED') { report('error','MIXED_PAINTS',node,'Mixed/rich-text paints require region-level export.');return []; }
  const out=[];const ps=paths(geometry,report,node);
  if (!ps.length && (paints??[]).some(p=>p.visible!==false)) report('error','MISSING_GEOMETRY',node,`No ${role} geometry was exposed.`);
  // Live Figma conformance confirms the API paint array is bottom-to-top.
  for(let index=0;index<(paints??[]).length;index++) {
    const p=paint(paints[index],report,node,size,role,context),mode=paints[index].blendMode??'NORMAL';
    if(p&&mode!=='NORMAL') {
      if(BLENDS[mode]) p.blend=BLENDS[mode];
      else report('error','PAINT_BLEND',node,`Paint blend mode ${mode} is not supported.`);
    }
    if(p && ps.length) out.push({paths:ps,paint:p,transform,size,paintIndex:index,role});
  }
  return out;
}
/** Figma spreads the outer contour, strokes included. Sharp corners stay sharp. */
function spreadContour(source,spread,inner,report) {
  const unsupported=message=>{report('error','SHADOW_SPREAD',source,message);return null;};
  const visible=list=>Array.isArray(list)&&list.some(p=>p.visible!==false&&(p.opacity??1)>0);
  const frame=['FRAME','COMPONENT','INSTANCE'].includes(source.type);
  const arc=source.arcData;
  const ellipse=source.type==='ELLIPSE'&&arc&&!arc.innerRadius&&Math.abs(Math.abs(arc.endingAngle-arc.startingAngle)-2*Math.PI)<1e-4;
  if(!ellipse&&source.type!=='RECTANGLE'&&!(frame&&source.clipsContent)) return unsupported('Shadow spread is supported on rectangles, full ellipses and frames that clip their content.');
  if(!visible(source.fills)) return unsupported('Shadow spread needs a visible fill on the layer.');
  if(source.cornerSmoothing) return unsupported('Shadow spread with corner smoothing is not implemented.');
  let stroke=0;
  if(visible(source.strokes)&&source.strokeAlign!=='INSIDE') {
    if(inner||!finite(source.strokeWeight)) return unsupported('Inner shadow spread needs an inside stroke, and drop shadow spread needs one stroke weight.');
    stroke=source.strokeAlign==='OUTSIDE'?source.strokeWeight:source.strokeWeight/2;
  }
  const {width,height}=source,grow=stroke+(inner?-spread:spread);
  const l=-grow,t=-grow,r=width+grow,b=height+grow;
  if(r<=l||b<=t) return [];
  let radii=[source.topLeftRadius??0,source.topRightRadius??0,source.bottomRightRadius??0,source.bottomLeftRadius??0];
  const fit=Math.min(1,...[[width,0,1],[width,3,2],[height,0,3],[height,1,2]].map(([side,i,j])=>radii[i]+radii[j]>0?side/(radii[i]+radii[j]):1));
  radii=radii.map(radius=>radius>0?Math.max(0,radius*fit+grow):0);
  if(!ellipse&&[[r-l,0,1],[r-l,3,2],[b-t,0,3],[b-t,1,2]].some(([side,i,j])=>radii[i]+radii[j]>side+1e-6)) return unsupported('This spread shrinks the layer below its corner radius, which has not been compared with Figma.');
  const [rx,ry]=ellipse?[Array(4).fill((r-l)/2),Array(4).fill((b-t)/2)]:[radii,radii];
  const k=1-.5522847498;
  return [{windingRule:'NONZERO',data:[
    `M${l+rx[0]} ${t}`,`L${r-rx[1]} ${t}`,`C${r-rx[1]*k} ${t} ${r} ${t+ry[1]*k} ${r} ${t+ry[1]}`,
    `L${r} ${b-ry[2]}`,`C${r} ${b-ry[2]*k} ${r-rx[2]*k} ${b} ${r-rx[2]} ${b}`,
    `L${l+rx[3]} ${b}`,`C${l+rx[3]*k} ${b} ${l} ${b-ry[3]*k} ${l} ${b-ry[3]}`,
    `L${l} ${t+ry[0]}`,`C${l} ${t+ry[0]*k} ${l+rx[0]*k} ${t} ${l+rx[0]} ${t}`,'Z'].join(' ')}];
}
function shadows(source,report) {
  const result=[];
  for(const effect of (source.effects??[]).filter(e=>e.visible!==false&&!['LAYER_BLUR','BACKGROUND_BLUR'].includes(e.type))) {
    const inner=effect.type==='INNER_SHADOW';
    if(!inner&&effect.type!=='DROP_SHADOW') {report('error','EFFECTS',source,`${effect.type} needs a native render pass; the effect was not approximated.`);continue;}
    const blend=BLENDS[effect.blendMode];
    if(!blend&&(effect.blendMode??'NORMAL')!=='NORMAL') {report('error','SHADOW_BLEND',source,`Shadow blend mode ${effect.blendMode} is not supported.`);continue;}
    const {color,offset,radius}=effect;
    if(!['r','g','b','a'].every(k=>finite(color?.[k]))||!finite(offset?.x)||!finite(offset?.y)||!finite(radius)||radius<0) {report('error','EFFECTS',source,'The shadow has missing or invalid values.');continue;}
    const shadow={kind:inner?'inner':'drop',color:rgba(color.r,color.g,color.b,color.a),offset:point(offset.x,offset.y),radius,...(blend?{blend}:{})};
    if(!inner&&effect.showShadowBehindNode===false) shadow.hiddenBehindLayer=true;
    if(effect.spread) {
      const contour=spreadContour(source,effect.spread,inner,report);
      if(!contour) continue;
      shadow.contour=contour;
    }
    result.push(shadow);
  }
  return result;
}
/** Radius of one kind of blur. Its place in the effect list does not matter in Figma. */
function blurRadius(source,type,report) {
  const effect=(source.effects??[]).find(e=>e.visible!==false&&e.type===type);
  if(!effect) return 0;
  if((effect.blurType??'NORMAL')!=='NORMAL') {report('error','BLUR_PROGRESSIVE',source,'Progressive blur is not implemented; only an even blur is.');return 0;}
  if(!finite(effect.radius)||effect.radius<0) {report('error','EFFECTS',source,'The blur has a missing or invalid radius.');return 0;}
  return effect.radius;
}
function motionBindings(source,report,options) {
  styleCoverage(source,report);
  manualCoverage(source,report);
  const animations=source.animations;
  const manual=source.manualKeyframeTracks;
  const hasResolved=animations && Object.keys(animations).length>0;
  const data=hasResolved?animations:(manual??{});
  const result=[];
  if (!hasResolved && Object.keys(data).length) report('warning','MANUAL_TRACK_FALLBACK',source,'Resolved animations unavailable; only exposed manual tracks are exported.');
  const map={TRANSLATION_X:['translationX'],TRANSLATION_Y:['translationY'],TRANSLATION_XY:['translationX','translationY'],
    OPACITY:['opacity'],ROTATION:['rotation'],SCALE_X:['scaleX'],SCALE_Y:['scaleY'],SCALE_XY:['scaleX','scaleY']};
  function add(field,binding,component) {
    try {
      const baseAll=value(binding.baseValue);
      const base=component===undefined?baseAll:[baseAll[component]];
      if (!base.every(finite)) throw new Error('Binding base dimensions do not match field');
      const sourceTracks=binding.tracks??[{keyframeOperation:'SET',keyframes:binding.keyframes}];
      if(!Array.isArray(sourceTracks) || !sourceTracks.length) throw new Error('Empty or invalid resolved track list');
      const tracks=sourceTracks.map(track=>{
        const timelineOffset=trackPlacement(track,source.animationStyles);
        const op=String(track.keyframeOperation??'SET').toLowerCase();
        if(!['set','offset','scale'].includes(op)) throw new Error(`Unknown track operation ${op}`);
        let previous=-Infinity;
        const keyframes=(track.keyframes??[]).map(k=>{
          if(!finite(k.timelinePosition)||k.timelinePosition<0||k.timelinePosition<=previous) throw new Error('Unsorted/duplicate keyframe times');
          previous=k.timelinePosition;
          const all=value(k.value);const v=component===undefined?all:[all[component]];
          if(v.length!==base.length || !v.every(finite)) throw new Error('Keyframe dimensions differ from base');
          return {time:k.timelinePosition,value:v,easing:easing(k.easing)};
        });
        if(!keyframes.length) throw new Error('Empty motion track');
        // Figma eases INTO a keyframe; the scene format eases out of one. The first
        // source easing never plays, and the last output easing is unused.
        keyframes.forEach((k,i)=>{if(i+1<keyframes.length) k.easing=keyframes[i+1].easing;});
        return {operation:op,keyframes,...(timelineOffset!==0?{timelineOffset}:{})};
      });
      if (tracks.length>64) throw new Error('At most 64 tracks per field are supported');
      const needed=field.includes(':')?4:1;
      if(base.length!==needed) throw new Error('Field/value dimension mismatch');
      if((field==='scaleX'||field==='scaleY')&&Math.abs(base[0])<1e-12) throw new Error('Cannot normalize scale from zero');
      // Figma Motion translation values are OFFSETS, unlike A→B absolute positions.
      // Live frame 2:9: static x=24, source keyframe=24, Figma renders x=48.
      // A resolved binding.baseValue may already include the static position.
      // Use a zero anchor for SET-led offset tracks; preserve raw sourceMotion.
      if(field==='translationX'||field==='translationY') {
        if(tracks[0]?.operation!=='set' && !tracks.every(t=>t.operation==='offset')) throw new Error('Non-SET translation supports additive OFFSET tracks only; SCALE-leading semantics remain unverified.');
        result.push({field,base:[0],tracks});
      } else result.push({field,base,tracks});
    } catch(error) { report('error','MOTION_BINDING',source,`${field}: ${error.message}`); }
  }
  for(const [name,binding] of Object.entries(data)) {
    if(!binding) continue;
    if(map[name]) {
      if(['ROTATION','SCALE_X','SCALE_Y','SCALE_XY'].includes(name)) {
        report('warning','EXPLICIT_TRANSFORM_ORIGIN',source,`Motion API does not supply a pivot here. Export uses the explicitly selected ${options.origin??'center'} origin; verify against Figma.`);
      }
      map[name].forEach((field,i)=>{
        if(result.some(b=>b.field===field)) report('error','DUPLICATE_MOTION_FIELD',source,`${field} is bound twice (for example XY and X); source composition is ambiguous.`);
        else add(field,binding,map[name].length>1?i:undefined);
      });
    } else if(name==='fills'||name==='strokes') {
      for(const [index,paintBinding] of Object.entries(binding)) {
        if(paintBinding?.properties) {report('error','SHADER_PROPERTY_MOTION',source,`${name}[${index}] shader parameter tracks are not implemented.`);continue;}
        const sourcePaint=source[name]?.[Number(index)];
        if(sourcePaint?.type!=='SOLID') {report('error','NON_SOLID_COLOR_MOTION',source,`${name}[${index}] color animation requires a solid paint.`);continue;}
        add(`${name}:${index}`,paintBinding);
      }
    } else {report('error','UNSUPPORTED_MOTION_FIELD',source,`${name} motion is not implemented. Its source data is retained.`);}
  }
  return result;
}

const MASKS={ALPHA:'alpha',VECTOR:'vector',LUMINANCE:'luminance'};
const BLENDS=Object.fromEntries(['DARKEN','MULTIPLY','LINEAR_BURN','COLOR_BURN','LIGHTEN','SCREEN','LINEAR_DODGE','COLOR_DODGE','OVERLAY','SOFT_LIGHT','HARD_LIGHT','DIFFERENCE','EXCLUSION','HUE','SATURATION','COLOR','LUMINOSITY']
  .map(mode=>[mode,mode.toLowerCase().replace(/_(.)/g,(_,letter)=>letter.toUpperCase())]));
/** Whether a mask is one sharp-cornered rectangle of one color, other than solid white, whose brightness Figma may ignore. */
function plainRectangle(node) {
  const draws=[];let opacity=1,effects=false;
  (function collect(n) {opacity*=n.opacity;draws.push(...n.draws);effects=effects||Boolean(n.shadows||n.blur);n.children.forEach(collect);})(node);
  const [draw]=draws;
  if(effects||draws.length!==1||draw.paint.kind!=='solid') return false;
  const {color,opacity:own}=draw.paint;
  return draw.paths.length===1&&!/[CQ]/.test(draw.paths[0].data)&&draw.paths[0].data.match(/L/g)?.length<=4&&Math.min(color.r,color.g,color.b,own*opacity)<1;
}
/** Whether anything in `node` blends with what lies beneath it. */
const blendsThrough=node=>node.draws.some(d=>d.paint.blend)||(node.shadows??[]).some(s=>s.blend)||node.children.some(c=>!c.mask&&(c.blend?c.blend!=='normal':blendsThrough(c)));
export function compileScene(snapshot,options={}) {
  const diagnostics=[];
  const sourceMotion={};
  const report=(severity,code,node,message)=>diagnostics.push({severity,code,nodeID:node.id??'',message});
  let duration=0,count=0,hasShadows=false,hasBlur=false,hasMask=false,hasBlend=false;
  // How many layers around the current one, itself included, are masks, and how many blur their background without a fill of their own.
  let insideMask=0,insideVectorMask=0,insideFrost=0;
  const timelineIDs=new Set();
  const viewport=options.viewport;
  if(viewport!==undefined && (!viewport || Array.isArray(viewport) || !['x','y','width','height'].every(key=>finite(viewport[key])) ||
    viewport.width<=0||viewport.height<=0||viewport.width>16384||viewport.height>16384)) {
    throw new Error('Viewport requires finite local x/y and positive width/height at most 16384');
  }
  const images=snapshot.images??{},used=new Set();
  // `fade` is null, or for layers inside a see-through layer: whether that is animated, and whether it has painted anything yet.
  function visit(source,root=false,depth=0,groupInverse=null,scaled=false,casting=false,fade=null) {
    if(++count>5000||depth>64) throw new Error('Export node/depth budget exceeded');
    if(!finite(source.width)||!finite(source.height)||source.width<0||source.height<0) throw new Error(`Invalid dimensions for ${source.id}`);
    for(const issue of source.captureDiagnostics??[]) report(issue.severity??'error',issue.code,source,issue.message);
    const spatial=source.transform3d;
    if((spatial&&spatial.type!=='NONE'&&spatial.visible!==false)||source.scene3d?.preserve3d) report('error','TRANSFORM_3D',source,'3D transforms are not implemented; the layer was not flattened.');
    if(source.type==='TRANSFORM_GROUP') report('error','TRANSFORM_GROUP',source,'Repeat and other transform modifiers are not implemented; only the original layers would be drawn.');
    if(source.documentColorProfile==='DISPLAY_P3') report('warning','COLOR_PROFILE',source,'This document uses Display P3. Mettle renders its color values as sRGB, so saturated colors will look different.');
    if(source.isMask) {
      if(root) report('error','MASK_ALONE',source,'This layer is a mask. Export the group or frame around it.');
      else if(!MASKS[source.maskType]) report('error','MASK_TYPE',source,`Mask type ${source.maskType} is not supported.`);
      // Figma casts nothing through a luminance mask, whatever its brightness.
      else if(source.maskType==='LUMINANCE'&&(casting||insideFrost)) report('error','MASK_LUMINANCE_SHAPE',source,'A luminance mask inside a layer with a shadow or background blur is not implemented.');
    }
    const blend=BLENDS[source.blendMode];
    if(source.blendMode&&!blend&&!['NORMAL','PASS_THROUGH'].includes(source.blendMode)) report('error','NODE_BLEND',source,`Layer blend mode ${source.blendMode} is not supported.`);
    if(blend&&root) report('warning','BLEND_ALONE',source,'The exported layer’s own blend mode is left out, because nothing lies beneath it.');
    if(source.regionalPaints) report('error','REGIONAL_PAINTS',source,'Vector regions have independent paints; region-level extraction is not implemented.');
    if(source.layoutMode&&source.layoutMode!=='NONE') report('info','LAYOUT_SNAPSHOT',source,'Resolved layout is exported at this size. No responsive layout engine is included.');
    casting=casting||(source.effects??[]).some(e=>e.visible!==false&&['DROP_SHADOW','INNER_SHADOW'].includes(e.type));
    const context={images,used,casting,masking:insideMask>0&&!insideVectorMask};
    // A clipped, filled frame casts its whole outline whatever its children leave empty.
    const filled=source.clipsContent&&Array.isArray(source.fills)&&source.fills.some(p=>p.type==='SOLID'&&p.visible!==false&&(p.opacity??1)>0);
    const ownTransform=affine(source.relativeTransform??[[1,0,0],[0,1,0]]);
    const output={id:source.id,name:source.name??source.id,transform:root?(viewport?{...IDENTITY,tx:-viewport.x,ty:-viewport.y}:IDENTITY):groupInverse?multiply(groupInverse,ownTransform):ownTransform,
      size:point(source.width,source.height),opacity:source.visible===false?0:(source.opacity??1),
      origin:options.origin==='topLeft'?point():point(source.width/2,source.height/2),draws:[],clip:[],bindings:[],children:[]};
    const geometrySource=source.outlinedText??source;
    const fillTransform=source.outlinedText?(geometrySource.localTransform??multiply(inverse(ownTransform),affine(geometrySource.relativeTransform))):IDENTITY;
    output.draws.push(...drawings(geometrySource.fillGeometry,geometrySource.fills,
      point(geometrySource.width,geometrySource.height),fillTransform,'fills',report,source,context));
    if(source.outlinedText) report('info','TEXT_OUTLINED',source,'Text is exported as native vector outlines, not font files or raster pixels. Text is no longer editable in the player.');
    if(source.strokeOutline) {
      const s=source.strokeOutline;
      output.draws.push(...drawings(s.fillGeometry,s.fills,point(s.width,s.height),
        s.localTransform??multiply(inverse(ownTransform),affine(s.relativeTransform)),'strokes',report,source,context));
    } else if(source.strokes?.some?.(p=>p.visible!==false)) {
      if(source.strokeAlign==='CENTER') output.draws.push(...drawings(source.strokeGeometry,source.strokes,output.size,IDENTITY,'strokes',report,source,context));
      else report('error','STROKE_OUTLINE',source,'Inside/outside strokes require successful source outline extraction.');
    }
    if(source.clipsContent) {
      output.clip=paths(source.fillGeometry,report,source);
      if(!output.clip.length) report('error','CLIP_GEOMETRY',source,'Figma did not expose the clipping path.');
    }
    if(options.includeMotion!==false && source.visible!==false) {
      output.bindings=motionBindings(source,report,options);
      if(groupInverse&&['a','b','c','d'].some(k=>Math.abs(groupInverse[k]-IDENTITY[k])>1e-7)&&output.bindings.some(b=>b.field.startsWith('translation'))) {
        report('warning','GROUP_MOTION_AXES',source,'This layer moves inside a rotated, scaled or flipped group. Whether Figma moves it along the group’s axes or the frame’s has not been verified.');
      }
      for(const b of output.bindings) for(const t of b.tracks) for(const k of t.keyframes) duration=Math.max(duration,k.time+(t.timelineOffset??0));
      for(const binding of Object.values(source.animations??{})) if(finite(binding?.timelineDuration)) duration=Math.max(duration,binding.timelineDuration);
      for(const timeline of source.timelines??[]) { if(finite(timeline.duration)) duration=Math.max(duration,timeline.duration);if(timeline.id) timelineIDs.add(timeline.id); }
    }
    const cast=shadows(source,report);
    scaled=scaled||output.bindings.some(b=>b.field==='scaleX'||b.field==='scaleY');
    const blur=blurRadius(source,'LAYER_BLUR',report),backgroundBlur=blurRadius(source,'BACKGROUND_BLUR',report);
    if(blur) output.blur=blur;
    if(backgroundBlur) output.backgroundBlur=backgroundBlur;
    if(blur||backgroundBlur) {
      hasBlur=true;
      if(scaled) report('warning','BLUR_SCALE_MOTION',source,'This blur keeps its strength while the layer scales. That has not been verified against Figma playback.');
    }
    const fading=output.bindings.some(b=>b.field==='opacity'),seeThrough=fading||output.opacity<1;
    if(backgroundBlur&&insideMask) report('error','MASK_BACKGROUND_BLUR',source,'A background blur on a mask or inside one is not implemented.');
    if(backgroundBlur) {
      if(fade?.painted) {
        if(fade.animated) report('warning','BACKGROUND_BLUR_FADE',source,'While the layer around it fades, this background blur may differ from Figma.');
        else report('error','BACKGROUND_BLUR_FADE',source,'This background blur lies over other content of a see-through layer. Figma’s own exports are inconsistent there.');
      }
      if((fade||seeThrough)&&!snapshot.fills?.some?.(p=>p.visible!==false)) report('warning','BACKGROUND_BLUR_TRANSPARENT',source,'This see-through background blur is only accurate over opaque artwork, and the exported frame has no fill.');
    }
    if(cast.length) {
      output.shadows=cast;hasShadows=true;
      if(scaled) report('warning','SHADOW_SCALE_MOTION',source,'This shadow keeps its blur and distance while the layer scales. That has not been verified against Figma playback.');
    }
    if(Object.keys(source.animations??{}).length||Object.keys(source.manualKeyframeTracks??{}).length||source.animationStyles?.length||source.timelines?.length||source.reactions?.length) {
      sourceMotion[source.id]={...(source.rawMotion??{animations:source.animations??null,manualKeyframeTracks:source.manualKeyframeTracks??null,animationStyles:source.animationStyles??[]}),
        timelines:source.timelines??[],variableResolutions:source.motionVariableResolutions??[],...(source.reactions?.length?{reactions:json(source.reactions)}:{})};
    }
    if(options.includePrototypeWarnings!==false && source.reactions?.length) report('warning','PROTOTYPE_EVENTS_NOT_EXPORTED',source,'Interactive event wiring is not part of a single-scene export. Use the two-frame compiler for a constrained A→B clip.');
    if(options.includeMotion!==false) for(const timeline of source.timelines??[]) {
      const unknown=Object.keys(timeline).filter(key=>!['id','duration'].includes(key));
      if(unknown.length) report('error','UNSUPPORTED_TIMELINE_DATA',source,`Timeline contains unhandled fields: ${unknown.join(', ')}. Audio and new timeline payloads must not be silently lost.`);
    }
    const siblings=source.itemReverseZIndex?[...source.children??[]].reverse():source.children??[];
    let children=siblings.filter(c=>c.visible!==false);
    // A mask covers what is painted after it, up to the next mask. A hidden mask still ends the one before.
    const masks=new Map();let mask=null;
    for(const child of siblings) {
      if(child.isMask) {mask=child.visible===false?null:{kind:MASKS[child.maskType]??'alpha',layers:0};if(mask) masks.set(child,mask);}
      else if(mask&&child.visible!==false) mask.layers++;
    }
    // Figma skips GROUP parents: relativeTransform is measured from the containing frame.
    let childInverse=null;
    if(source.type==='GROUP'&&children.length) {
      try {childInverse=inverse(ownTransform);}
      catch {report('error','GROUP_TRANSFORM',source,'This group is collapsed to zero width or height, so its layers cannot be placed.');children=[];}
    }
    const animated=fade?fade.animated&&(fading||!seeThrough):fading,painted=fade?.painted||output.draws.some(d=>d.role==='fills')||cast.length>0||backgroundBlur>0;
    const frosted=backgroundBlur&&!filled?1:0;
    insideFrost+=frosted;
    let beneath=painted;
    output.children=children.map(c=>{
      const mask=masks.get(c);
      const vector=mask?.kind==='vector'?1:0;
      if(mask) {hasMask=true;insideMask++;insideVectorMask+=vector;}
      const child=visit(c,false,depth+1,childInverse,scaled,casting&&!filled,fade||seeThrough?{animated,painted:beneath}:null);
      if(mask?.kind==='luminance'&&plainRectangle(child)) report('warning','MASK_LUMINANCE_PLAIN',c,'If this one-color rectangle covers everything it masks, Figma ignores its brightness and uses only its opacity. Mettle uses the brightness.');
      if(mask) {child.mask=mask;insideMask--;insideVectorMask-=vector;} else beneath=true;
      return child;
    });
    insideFrost-=frosted;
    // Figma ignores the blend mode of a mask.
    if(!root&&!source.isMask) {
      if(blend) output.blend=blend;
      else if(source.blendMode==='NORMAL'&&blendsThrough(output)) output.blend='normal';
    }
    hasBlend=hasBlend||[output,...output.draws.map(d=>d.paint),...(output.shadows??[])].some(x=>x.blend);
    return output;
  }
  const root=visit(snapshot,true);
  if(timelineIDs.size>1) report('error','MULTIPLE_TIMELINES',snapshot,'Independent/nested timelines need explicit coordination; this player exports a single timeline.');
  const scene={name:snapshot.name??'Figma scene',width:viewport?.width??snapshot.width,height:viewport?.height??snapshot.height,duration,loop:options.loop??'once',root};
  if(used.size) {
    scene.images=Object.fromEntries([...used].map(hash=>[hash,{data:images[hash].data,width:images[hash].width,height:images[hash].height}]));
    checkImageLimits(scene,snapshot,report);
  }
  // Older players ignore unknown keys and would drop effects without a word.
  return {format:'figma-metal',version:hasBlend?7:hasMask?6:hasBlur?5:used.size?4:hasShadows?3:2,scenes:[scene],diagnostics,sourceMotion,motionSupport:{...MOTION_SUPPORT},exporter:{name:'Mettle',version:'0.3.0',source:'Figma Plugin API'}};
}

/** The player refuses more than 1024 images, images over 4096 pixels on a side, more than 64 megapixels and files over 32 MiB, of which 4 are left for the artwork. */
function checkImageLimits(scene,node,report) {
  const size=Object.values(scene.images).reduce((total,image)=>total+image.data.length,0);
  if(size>28*1024*1024) report('error','IMAGE_BYTES',node,`The images take ${Math.ceil(size/1024/1024)} MB in this export; the limit is 28 MB.`);
  const count=Object.keys(scene.images).length;
  if(count>1024) report('error','IMAGE_BYTES',node,`This export has ${count} different images; the limit is 1024.`);
  const largest=Math.max(...Object.values(scene.images).flatMap(image=>[image.width,image.height]));
  if(largest>4096) report('error','IMAGE_BYTES',node,`An image in this export is ${largest} pixels on its longer side; the limit is 4096.`);
  const pixels=Object.values(scene.images).reduce((total,image)=>total+image.width*image.height,0);
  if(pixels>64*1024*1024) report('error','IMAGE_BYTES',node,'The images in this export have more than 64 megapixels in total, the limit for graphics memory.');
}
/** Strict, bounded Smart-Animate-style A→B compiler: stable geometry, translation,
 * opacity, solid colors and solid fill appearance. Rejects topology/size/rotation
 * changes instead of crossfading them.
 * Match by unique hierarchical layer NAME, never by guessed pixel proximity.
 */
export function compileTransition(a,b,options={}) {
  const first=compileScene(a,{...options,includeMotion:false,includePrototypeWarnings:false}),second=compileScene(b,{...options,includeMotion:false,includePrototypeWarnings:false});
  first.diagnostics.push(...second.diagnostics);first.version=Math.max(first.version,second.version);
  const report=(code,id,message)=>first.diagnostics.push({severity:'error',code,nodeID:id,message});
  const duration=options.duration??.6;
  const delay=options.delay??0;
  if(!finite(duration)||duration<=0||duration>3600) throw new Error('Transition duration must be greater than 0 and at most 3600 seconds');
  if(!finite(delay)||delay<0||delay>3600) throw new Error('Transition delay must be 0...3600 seconds');
  const ease=easing(options.easing??{type:'EASE_IN_AND_OUT'});
  first.scenes[0].duration=delay+duration;first.scenes[0].name=`${a.name} → ${b.name}`;
  if(a.width!==b.width||a.height!==b.height) report('TRANSITION_SIZE',a.id,'A and B must have the same frame dimensions.');
  const indexSource=root=>{
    const index=new Map();
    function visit(node) {index.set(node.id,node);for(const child of node.children??[]) if(child.visible!==false) visit(child);}
    visit(root);return index;
  };
  const sourcesA=indexSource(a),sourcesB=indexSource(b);
  function sameUnpaintedGeometry(draw,source) {
    const geometry=source.outlinedText??source;
    const transform=source.outlinedText?(geometry.localTransform??multiply(inverse(affine(source.relativeTransform??[[1,0,0],[0,1,0]])),affine(geometry.relativeTransform))):IDENTITY;
    const geometryPaths=(geometry.fillGeometry??[]).map(path=>({data:path.data,windingRule:path.windingRule}));
    return equal(draw.paths,geometryPaths)&&equal(draw.transform,transform)&&equal(draw.size,point(geometry.width,geometry.height));
  }
  function track(node,field,base,target) {
    if(equal(base,target)) return;
    node.bindings.push({field,base,tracks:[{operation:'set',...(delay?{timelineOffset:delay}:{}),keyframes:[{time:0,value:base,easing:ease},{time:duration,value:target,easing:{kind:'linear',control:[]}}]}]});
  }
  function compare(x,y) {
    if(!equal(x.size,y.size)||!equal(x.clip,y.clip)) report('TRANSITION_GEOMETRY',x.id,'Animated size/clip geometry is not implemented.');
    if(!equal(x.shadows,y.shadows)) report('TRANSITION_SHADOW',x.id,'Animated shadows are not implemented.');
    if(!equal(x.blur,y.blur)||!equal(x.backgroundBlur,y.backgroundBlur)) report('TRANSITION_BLUR',x.id,'Animated blur is not implemented.');
    if(x.blend!==y.blend) report('TRANSITION_BLEND',x.id,'Changing a blend mode is not implemented.');
    if(!equal(x.mask,y.mask)) report('TRANSITION_MASK',x.id,'Changing a mask is not implemented.');
    if(['a','b','c','d'].some(k=>Math.abs(x.transform[k]-y.transform[k])>1e-7)) report('TRANSITION_LINEAR_TRANSFORM',x.id,'A→B rotation, skew, or scale changes are not implemented.');
    track(x,'translationX',[x.transform.tx],[y.transform.tx]);track(x,'translationY',[x.transform.ty],[y.transform.ty]);
    track(x,'opacity',[x.opacity],[y.opacity]);
    const drawKey=draw=>`${draw.role}:${draw.paintIndex}`;
    const fromDraws=new Map(x.draws.map(draw=>[drawKey(draw),draw]));
    const toDraws=new Map(y.draws.map(draw=>[drawKey(draw),draw]));
    for(const key of new Set([...fromDraws.keys(),...toDraws.keys()])) {
      let d=fromDraws.get(key),target=toDraws.get(key);
      if(!d||!target) {
        const existing=d??target;
        // Material's real Switch hover state adds a solid state-layer fill to
        // an existing, unchanged circle. A transparent endpoint of that exact
        // source fill is sufficient; no contour or color has to be invented.
        if(existing.role!=='fills'||existing.paint.kind!=='solid') {
          report('TRANSITION_DRAW_COUNT',x.id,'Only solid fills on unchanged source geometry can appear or disappear.');continue;
        }
        if(!sameUnpaintedGeometry(existing,d?sourcesB.get(y.id):sourcesA.get(x.id))) {
          report('TRANSITION_DRAW_GEOMETRY',x.id,'An appearing/disappearing fill also changes source geometry; shape morphs are not implemented.');continue;
        }
        const transparent=json(existing);transparent.paint.opacity=0;
        if(!d) {d=transparent;x.draws.push(d);} else target=transparent;
      }
      if(!equal(d.paths,target.paths)||!equal(d.transform,target.transform)||!equal(d.size,target.size)||d.role!==target.role||d.paintIndex!==target.paintIndex) {
        report('TRANSITION_DRAW_GEOMETRY',x.id,'Path morphs/different source geometry are not implemented.');continue;
      }
      if(d.paint.blend!==target.paint.blend) {report('TRANSITION_BLEND',x.id,'Changing a blend mode is not implemented.');continue;}
      if(d.paint.kind==='solid'&&target.paint.kind==='solid') {
        const effective=p=>[p.color.r,p.color.g,p.color.b,p.color.a*p.opacity];
        track(x,`${d.role}:${d.paintIndex}`,effective(d.paint),effective(target.paint));
      } else if(!equal(d.paint,target.paint)) report('TRANSITION_PAINT',x.id,'Animated gradients and images are not implemented.');
    }
    // Newly admitted fills keep the source's paint-stack order and stay below
    // strokes, including when some source paint entries were invisible.
    x.draws.sort((l,r)=>(l.role===r.role?l.paintIndex-r.paintIndex:l.role==='fills'?-1:1));
    const names=x.children.map(n=>n.name),other=y.children.map(n=>n.name);
    if(new Set(names).size!==names.length||new Set(other).size!==other.length) {report('AMBIGUOUS_LAYER_NAMES',x.id,'Sibling names must be unique for deterministic matching.');return;}
    if(!equal(names,other)) {report('TRANSITION_HIERARCHY',x.id,'Layer additions/removals/reordering are not implemented.');return;}
    x.children.forEach((child,i)=>compare(child,y.children[i]));
  }
  compare(first.scenes[0].root,second.scenes[0].root);
  first.sourceMotion={from:first.sourceMotion,to:second.sourceMotion};
  first.exporter.mode='two-frame-transition';
  return first;
}
