import {compileScene,compileTransition} from './compiler.mjs';

/** The host and command-line replay share this contract. A Community URL alone
 * is provenance, not source data; only captured Figma nodes enter the compiler. */
export const CAPTURE_FORMAT='mettle-source';
const copy=value=>JSON.parse(JSON.stringify(value));
const finite=value=>typeof value==='number'&&Number.isFinite(value);

function localRenderBounds(snapshot) {
  const matrix=snapshot.absoluteTransform,bounds=snapshot.absoluteRenderBounds;
  if(!Array.isArray(matrix)||matrix.length!==2||matrix.some(row=>!Array.isArray(row)||row.length!==3||!row.every(finite))||
    matrix[0][0]!==1||matrix[0][1]!==0||matrix[1][0]!==0||matrix[1][1]!==1) return null;
  if(!bounds||!['x','y','width','height'].every(key=>finite(bounds[key]))||bounds.width<=0||bounds.height<=0) return null;
  const local={x:bounds.x-matrix[0][2],y:bounds.y-matrix[1][2],width:bounds.width,height:bounds.height};
  return Object.values(local).every(finite)?local:null;
}

/** Only the provider's PNG header determines the raster size. The artwork stays
 * in the captured vector geometry, and the original PNG is a separate reference. */
export function referenceViewport(snapshot,png) {
  const bounds=localRenderBounds(snapshot);
  if(!bounds) throw new Error(`Figma reference bounds require an unrotated, unscaled selected root with visible render bounds (${snapshot.name??snapshot.id}).`);
  const signature=[137,80,78,71,13,10,26,10];
  if(!png||!Number.isInteger(png.length)||png.length<33||
    signature.some((byte,index)=>png[index]!==byte)||
    png[8]!==0||png[9]!==0||png[10]!==0||png[11]!==13||
    png[12]!==73||png[13]!==72||png[14]!==68||png[15]!==82||
    Array.from({length:8},(_,index)=>png[index+16]).some(byte=>!Number.isInteger(byte)||byte<0||byte>255)) {
    throw new Error(`Figma did not return a valid PNG reference for ${snapshot.name??snapshot.id}.`);
  }
  const uint32=offset=>png[offset]*0x1000000+png[offset+1]*0x10000+png[offset+2]*0x100+png[offset+3];
  const width=uint32(16),height=uint32(20);
  if(width<1||height<1||width>16384||height>16384) throw new Error('Figma reference dimensions must be between 1 and 16384 pixels.');
  return {x:bounds.x,y:bounds.y,width,height};
}

export function findTransitions(root,destination) {
  const literalID=typeof destination==='string';
  const target=literalID?{id:destination}:destination;
  const matches=[],counterparts=new Map();let count=0;
  const layerName=node=>node.name??node.id;
  function counterpart(path) {
    if(!path) return null;
    const key=JSON.stringify(path);
    if(counterparts.has(key)) return counterparts.get(key);
    let node=target;
    for(const name of path) {
      const candidates=(node?.children??[]).filter(child=>child.visible!==false&&layerName(child)===name);
      if(candidates.length!==1) {node=null;break;}
      node=candidates[0];
    }
    counterparts.set(key,node);return node;
  }
  function visit(node,path=[],scope=null,depth=0) {
    if(++count>5000||depth>64) throw new Error('Transition source node/depth budget exceeded');
    if(node.visible===false) return;
    if(node.type==='INSTANCE'||node.type==='COMPONENT') scope={node,path};
    for(const reaction of node.reactions??[]) {
      for(const action of reaction.actions??(reaction.action?[reaction.action]:[])) {
        let matchesDestination=action.destinationId===target.id;
        if(action.navigation==='CHANGE_TO'&&!literalID) {
          // CHANGE_TO applies to its containing instance. A component ID shared
          // by an unrelated destination instance cannot identify that instance.
          // Match the corresponding scope by its unique layer-name path; the
          // selected roots' names may differ between prototype states.
          const corresponding=scope?counterpart(scope.path):null;
          const componentID=corresponding?.type==='COMPONENT'?corresponding.id:
            corresponding?.type==='INSTANCE'?corresponding.sourceComponent?.id:undefined;
          matchesDestination=typeof componentID==='string'&&action.destinationId===componentID;
        }
        if(matchesDestination&&action.transition?.type==='SMART_ANIMATE') {
          if(action.navigation&&!['NAVIGATE','CHANGE_TO'].includes(action.navigation)) continue;
          const delay=reaction.trigger?.type==='AFTER_TIMEOUT'?reaction.trigger.timeout:0;
          if(!finite(delay)||delay<0) throw new Error(`Invalid source delay on ${node.name??node.id}.`);
          matches.push({nodeID:node.id,trigger:copy(reaction.trigger??{}),
            action:copy(action),duration:action.transition.duration,easing:action.transition.easing,delay});
        }
      }
    }
    const children=(node.children??[]).filter(child=>child.visible!==false),counts=new Map();
    for(const child of children) counts.set(layerName(child),(counts.get(layerName(child))??0)+1);
    for(const child of children) visit(child,path&&counts.get(layerName(child))===1?[...path,layerName(child)]:null,scope,depth+1);
  }
  visit(root);
  return matches;
}

export function makeCapture(nodes,{mode='motion',startNodeID='auto',duration=.6,loop='once',origin='center',viewport}={},provenance={}) {
  if(!['motion','static','transition'].includes(mode)) throw new Error('Choose Motion, static artwork, or a two-frame transition.');
  const count=mode==='transition'?2:1;
  if(nodes.length!==count) throw new Error(`Select exactly ${count} frame/component${count===2?'s':''}.`);
  if(!['once','loop','pingPong'].includes(loop)) throw new Error('Invalid playback mode.');
  if(!['center','topLeft'].includes(origin)) throw new Error('Invalid transform origin.');
  let ordered=[...nodes],transition=null;
  const options={loop,origin,includeMotion:mode==='motion'};
  if(viewport!==undefined) options.viewport=copy(viewport);
  const notes=[];
  if(viewport===undefined) for(const node of nodes) {
    const bounds=localRenderBounds(node),epsilon=1e-3;
    if(bounds&&finite(node.width)&&finite(node.height)&&
      (bounds.x < -epsilon||bounds.y < -epsilon||bounds.x+bounds.width > node.width+epsilon||bounds.y+bounds.height > node.height+epsilon)) {
      notes.push({severity:'warning',code:'CONTENT_OUTSIDE_CANVAS',nodeID:node.id,
        message:'Visible content extends beyond the selected canvas and will be clipped. For static artwork or two states, enable “Use Figma reference bounds” to include the overflow and save independent source references.'});
    }
  }
  if(mode==='transition') {
    if(nodes[0].id===nodes[1].id) throw new Error('Choose two different frames.');
    if(startNodeID==='auto') {
      const forward=findTransitions(nodes[0],nodes[1]),reverse=findTransitions(nodes[1],nodes[0]);
      if(Boolean(forward.length)===Boolean(reverse.length)) {
        throw new Error(forward.length
          ? 'Both frames have a Smart Animate connection. Choose the start frame explicitly.'
          : 'No Smart Animate connection joins these selections. Choose the start frame to create an explicit A → B clip.');
      }
      if(reverse.length) ordered.reverse();
    } else {
      if(!nodes.some(node=>node.id===startNodeID)) throw new Error('The start frame is no longer selected. Inspect the selection again.');
      if(ordered[0].id!==startNodeID) ordered.reverse();
    }
    const matches=findTransitions(ordered[0],ordered[1]);
    const timingKeys=new Set(matches.map(match=>JSON.stringify([match.duration,match.easing,match.delay])));
    if(timingKeys.size>1) throw new Error('Several source interactions have different timing. Select a pair with one unambiguous transition.');
    transition=matches[0]??null;
    if(transition) {
      if(!finite(transition.duration)||transition.duration<=0) throw new Error('The source transition has no valid duration.');
      if(!transition.easing) throw new Error('The source transition has no captured easing.');
      options.duration=transition.duration;options.easing=transition.easing;options.delay=transition.delay;
      notes.push({severity:'info',code:'SOURCE_TRANSITION',nodeID:transition.nodeID,
        message:`${ordered[0].name} → ${ordered[1].name}: source ${transition.duration}s Smart Animate transition, ${transition.delay}s delay. This clip does not run a prototype state machine.`});
    } else {
      options.duration=duration;options.delay=0;
      notes.push({severity:'warning',code:'EXPLICIT_TRANSITION_TIMING',nodeID:ordered[0].id,
        message:'This is an explicitly requested A → B clip. Timing comes from the panel; no matching source interaction was found.'});
    }
  }
  return {format:CAPTURE_FORMAT,version:1,mode,nodes:copy(ordered),options,transition,notes,provenance:copy(provenance)};
}

export function compileCapture(capture) {
  if(capture?.format!==CAPTURE_FORMAT||capture.version!==1) throw new Error('Expected a Mettle source capture (version 1).');
  if(!['motion','static','transition'].includes(capture.mode)) throw new Error('Unknown source capture mode.');
  const count=capture.mode==='transition'?2:1;
  if(!Array.isArray(capture.nodes)||capture.nodes.length!==count) throw new Error(`Capture requires ${count} source nodes.`);
  const options={...capture.options,includeMotion:capture.mode==='motion'};
  const document=capture.mode==='transition'
    ? compileTransition(capture.nodes[0],capture.nodes[1],options)
    : compileScene(capture.nodes[0],options);
  document.diagnostics.push(...(capture.notes??[]));
  if(capture.mode==='motion'&&!summarize(document).bindings) {
    document.diagnostics.push({severity:'warning',code:'NO_MOTION_TRACKS',nodeID:capture.nodes[0].id,
      message:'No executable motion tracks were captured. This export is static. Prototype interactions require the two-frame mode; static library variants do not imply animation.'});
  }
  document.provenance={...capture.provenance,captureFormat:CAPTURE_FORMAT,captureVersion:1,mode:capture.mode,
    sourceNodeIDs:capture.nodes.map(node=>node.id)};
  return document;
}

export function summarize(document) {
  let nodes=0,bindings=0,draws=0;
  function visit(node) {nodes++;bindings+=node.bindings.length;draws+=node.draws.length;node.children.forEach(visit);}
  document.scenes.forEach(scene=>visit(scene.root));
  return {nodes,bindings,draws,duration:document.scenes[0]?.duration??0,
    errors:document.diagnostics.filter(issue=>issue.severity==='error').length,
    warnings:document.diagnostics.filter(issue=>issue.severity==='warning').length};
}

const FIXES={
  AMBIGUOUS_LAYER_NAMES:'Give layers inside the same parent different names, using the same names in both states.',
  BACKGROUND_BLUR_FADE:'Set the opacity of the layer around it to 100%, or move the blurred panel out of that layer.',
  BACKGROUND_BLUR_TRANSPARENT:'Give the frame a fill, or keep opaque artwork behind the panel.',
  BLEND_ALONE:'Export the frame around this layer to include the blend.',
  BLUR_PROGRESSIVE:'Switch the blur from Progressive to Uniform.',
  BLUR_SCALE_MOTION:'Compare the blur with Figma while the layer scales.',
  CLIP_GEOMETRY:'Turn off “Clip content” on this frame, or recreate the frame.',
  COLOR_PROFILE:'Check saturated colors on a device, or switch the file to sRGB in Figma’s color settings.',
  CONTENT_OUTSIDE_CANVAS:'Enlarge the frame or move the layers inside it. Static and two-state exports can use Figma reference bounds instead.',
  DUPLICATE_MOTION_FIELD:'Animate either the combined property or its separate X and Y, not both.',
  EFFECTS:'Remove or hide this effect. Shadows, layer blur and background blur are supported; glass, noise and texture are not.',
  EXPLICIT_TRANSFORM_ORIGIN:'Compare the rotation or scaling with Figma. If it pivots from the wrong point, change the origin under the advanced options.',
  EXPLICIT_TRANSITION_TIMING:'Connect the two states with a Smart Animate interaction, or confirm that the duration in this panel is right.',
  GRADIENT_STOPS:'Use between 2 and 64 gradient stops.',
  GROUP_MOTION_AXES:'Compare the direction of movement with Figma, or ungroup the layer.',
  GROUP_TRANSFORM:'Give the group a visible width and height, or ungroup it.',
  IMAGE_ADJUSTMENTS:'Reset the image adjustments, or export the adjusted picture from Figma and place it again.',
  IMAGE_BYTES:'Replace large images with smaller ones. A phone screen rarely needs more than 1300 pixels across.',
  IMAGE_FORMAT:'Export the picture from Figma as PNG or JPEG and place it again. Animated GIFs are not supported.',
  IMAGE_PLACEMENT:'Set the image to Fill, Fit, Crop or Tile again.',
  IMAGE_SHADOW:'Resize the layer to the picture, or set the image to Fill.',
  IMAGE_STROKE:'Use a solid or gradient stroke.',
  IMAGE_TEXT:'Flatten the text in Figma first, or use a solid fill.',
  IMAGE_UNAVAILABLE:'Wait for the image to load in Figma, or place it again.',
  INSTANCE_COMPONENT_UNAVAILABLE:'Choose the start state in this panel instead of following the source interaction.',
  MASK_ALONE:'Select the group or frame that holds the mask and the layers it covers.',
  MASK_BACKGROUND_BLUR:'Remove the background blur from the mask. Layers the mask covers can keep theirs.',
  MASK_IMAGE:'Resize the mask to the picture, or set the image to Fill.',
  MASK_LUMINANCE_PLAIN:'Use an alpha mask with the opacity you want, or give the mask a gradient.',
  MASK_LUMINANCE_SHAPE:'Use an alpha mask, or move the shadow or background blur off the layer around the mask.',
  MASK_TYPE:'Set the mask to Alpha, Vector or Luminance in Figma.',
  MANUAL_TRACK_FALLBACK:'Play the animation once in Figma, then inspect it again. Compare the timing if this stays.',
  MISSING_GEOMETRY:'Check that the layer has a size, or flatten it, then inspect again.',
  MIXED_PAINTS:'Split the text into layers with one color each.',
  MOTION_API_UNAVAILABLE:'Update the Figma desktop app. If this artwork is static, choose “Static artwork”.',
  MOTION_BINDING:'Change this property to a supported easing or keyframe type. Spring easings are not supported yet.',
  MOTION_VARIABLE_UNRESOLVED:'Check that the variable still exists and is available to this file, or use a fixed value.',
  MULTIPLE_TIMELINES:'Move the animation onto one timeline, or export each animated frame separately.',
  NODE_BLEND:'Choose another blend mode for this layer.',
  NO_MOTION_TRACKS:'Add keyframes to the frame, or choose “Static artwork” or “Smart Animate · two states”.',
  NON_SOLID_COLOR_MOTION:'Animate a solid fill or stroke instead.',
  PAINT_BLEND:'Choose another blend mode for this fill or stroke.',
  PATH_DATA:'Simplify the vector or split it into smaller layers.',
  PATH_WINDING:'Flatten the vector in Figma, then inspect again.',
  PRESET_MOTION_UNAVAILABLE:'Play the animation once in Figma, then inspect it again.',
  PROTOTYPE_EVENTS_NOT_EXPORTED:'Handle taps in your app. To export the transition itself, choose “Smart Animate · two states”.',
  REGIONAL_PAINTS:'Split the vector so each region with its own fill is a separate layer.',
  SHADOW_BLEND:'Choose another blend mode for this shadow.',
  SHADOW_SCALE_MOTION:'Compare the shadow with Figma while the layer scales.',
  SHADOW_SPREAD:'Set the shadow’s spread to 0, or use it on a filled rectangle, a full ellipse or a frame with “Clip content” on.',
  SHADER_PROPERTY_MOTION:'Remove the shader animation from this layer.',
  STROKE_OUTLINE:'Use a center-aligned stroke, or outline the stroke in Figma.',
  STROKE_OUTLINE_FAILED:'Outline the stroke in Figma, then inspect again.',
  TEXT_OUTLINE_FAILED:'Install the missing font and use one color per text layer, or outline the text in Figma.',
  TRANSFORM_3D:'Turn off the 3D transform on this layer.',
  TRANSFORM_GROUP:'Flatten or ungroup this repeat so each copy is a real layer.',
  TRANSITION_BLEND:'Use the same blend mode in both states.',
  TRANSITION_BLUR:'Use the same blur in both states.',
  TRANSITION_DRAW_COUNT:'Use the same fills and strokes in both states. Fade one with opacity instead of removing it.',
  TRANSITION_DRAW_GEOMETRY:'Use the same shape in both states. Only position, opacity and solid colors can change.',
  TRANSITION_GEOMETRY:'Keep the layer the same size in both states.',
  TRANSITION_HIERARCHY:'Use the same layers in the same order in both states. Hide a layer with 0% opacity instead of removing it.',
  TRANSITION_LINEAR_TRANSFORM:'Keep rotation and scale the same in both states, or animate them with keyframes.',
  TRANSITION_MASK:'Mask the same layers in the same way in both states.',
  TRANSITION_PAINT:'Use the same gradient or image in both states.',
  TRANSITION_SHADOW:'Use the same shadows in both states.',
  TRANSITION_SIZE:'Make both frames the same size.',
  UNRESOLVED_ANIMATION_STYLE:'Wait a moment or play the animation in Figma, then inspect again.',
  UNRESOLVED_MANUAL_TRACK:'Wait a moment or play the animation in Figma, then inspect again.',
  UNSUPPORTED_MOTION_FIELD:'Remove this animated property. Position, rotation, scale, opacity and solid colors are supported.',
  UNSUPPORTED_PAINT:'Use a solid, linear gradient, radial gradient or image fill.',
  UNSUPPORTED_TIMELINE_DATA:'Remove audio or other new timeline content before exporting.'
};

/** Diagnostics for the panel: repeats merged, blocking problems first. */
export function listIssues(document,source) {
  const names=new Map(),merged=new Map(),order=['error','warning','info'];
  const visit=node=>{names.set(node.id,node.name??node.id);node.children?.forEach(visit);};
  source.nodes.forEach(visit);
  for(const {severity,code,nodeID,message} of document.diagnostics) {
    const key=JSON.stringify([severity,code,message]);
    if(!merged.has(key)) merged.set(key,{severity,code,message,fix:FIXES[code]??'',layers:[]});
    const layers=merged.get(key).layers;
    if(nodeID&&!layers.some(layer=>layer.id===nodeID)) layers.push({id:nodeID,name:names.get(nodeID)??nodeID});
  }
  return [...merged.values()].sort((a,b)=>order.indexOf(a.severity)-order.indexOf(b.severity));
}
