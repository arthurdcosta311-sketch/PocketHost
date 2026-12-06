//
//  scratch-player.js
//  PocketHost
//
//  Runs a Scratch 3 project (.sb3) that PocketHost unpacked into a folder of
//  the hosted site. The page passes that folder in `?project=`, and everything
//  the project needs — project.json, the costumes and the sounds — is read from
//  it. The stage is 480 × 360 and the scripts run 30 times a second, as they
//  do in Scratch, with one loop iteration per step unless the block runs
//  without a screen refresh.
//

(function () {
  'use strict';

  const STAGE_WIDTH = 480;
  const STAGE_HEIGHT = 360;
  const STEP_MS = 1000 / 30;

  const canvas = document.getElementById('stage');
  const context = canvas.getContext('2d');
  const overlay = document.getElementById('bubbles');
  const statusLine = document.getElementById('status');
  const askForm = document.getElementById('ask');
  const askQuestion = document.getElementById('question');
  const askInput = document.getElementById('answer');

  let base = new URLSearchParams(location.search).get('project') || '/';
  if (!base.startsWith('/')) base = '/' + base;
  if (!base.endsWith('/')) base += '/';

  // MARK: - Values

  function toNumber(value) {
    if (typeof value === 'number') return isFinite(value) ? value : 0;
    const number = Number(value);
    return isFinite(number) ? number : 0;
  }

  function toStringValue(value) {
    return value === null || value === undefined ? '' : String(value);
  }

  function toBoolean(value) {
    if (typeof value === 'boolean') return value;
    if (typeof value === 'number') return value !== 0 && !isNaN(value);
    const text = toStringValue(value).toLowerCase();
    return text !== '' && text !== '0' && text !== 'false';
  }

  function compareValues(a, b) {
    const left = toStringValue(a);
    const right = toStringValue(b);
    const leftNumber = Number(left);
    const rightNumber = Number(right);

    if (left.trim() !== '' && right.trim() !== ''
        && !isNaN(leftNumber) && !isNaN(rightNumber)) {
      if (leftNumber === rightNumber) return 0;
      return leftNumber < rightNumber ? -1 : 1;
    }

    const leftText = left.toLowerCase();
    const rightText = right.toLowerCase();
    if (leftText === rightText) return 0;
    return leftText < rightText ? -1 : 1;
  }

  // MARK: - Project

  let stage = null;
  let drawOrder = [];
  let threads = [];
  let cloneCount = 0;
  let answerValue = '';
  let pendingAsk = null;
  let timerStart = performance.now();
  let frameIndex = 0;
  const keysDown = new Set();
  let pointerDown = false;
  let pointerX = 0;
  let pointerY = 0;

  function makeCostume(json) {
    const format = (json.dataFormat || '').toLowerCase();
    return {
      name: json.name,
      file: json.md5ext || json.assetId + '.' + json.dataFormat,
      format: format,
      resolution: Math.max(1, toNumber(json.bitmapResolution) || 1),
      centerX: toNumber(json.rotationCenterX),
      centerY: toNumber(json.rotationCenterY),
      image: null,
      width: 0,
      height: 0,
      centerLeft: 0,
      centerTop: 0
    };
  }

  function makeTarget(json, isClone) {
    const target = {
      id: json.id,
      isStage: Boolean(json.isStage),
      name: json.name,
      blocks: json.blocks || {},
      variables: {},
      lists: {},
      broadcasts: {},
      costumes: (json.costumes || []).map(makeCostume),
      sounds: (json.sounds || []).map(function (sound) {
        return {
          name: sound.name,
          file: sound.md5ext || sound.assetId + '.' + sound.dataFormat,
          rate: sound.rate || 48000,
          buffer: null
        };
      }),
      x: toNumber(json.x),
      y: toNumber(json.y),
      direction: toNumber(json.direction) || 90,
      size: json.size === undefined ? 100 : toNumber(json.size),
      volume: json.volume === undefined ? 100 : toNumber(json.volume),
      visible: json.visible !== false,
      rotationStyle: json.rotationStyle || 'all around',
      costumeIndex: Math.max(0, toNumber(json.currentCostume)),
      layerOrder: toNumber(json.layerOrder),
      effects: Object.create(null),
      speech: '',
      speechKind: 'say',
      bubble: null,
      isClone: Boolean(isClone),
      deleted: false
    };

    Object.keys(json.variables || {}).forEach(function (id) {
      const value = json.variables[id];
      target.variables[id] = { name: value[0], value: value[1] };
    });
    Object.keys(json.lists || {}).forEach(function (id) {
      const value = json.lists[id];
      target.lists[id] = {
        name: value[0],
        value: Array.isArray(value[1]) ? value[1].slice() : []
      };
    });
    Object.keys(json.broadcasts || {}).forEach(function (id) {
      target.broadcasts[id] = json.broadcasts[id];
    });

    return target;
  }

  function sprites() {
    return drawOrder.filter(function (target) { return target !== stage; });
  }

  function findSprite(name) {
    return sprites().find(function (target) {
      return target.name.toLowerCase() === String(name).toLowerCase();
    }) || null;
  }

  function currentCostume(target) {
    if (!target || !target.costumes.length) return null;
    const index = Math.max(0, Math.min(target.costumes.length - 1, Math.round(target.costumeIndex) || 0));
    return target.costumes[index] || null;
  }

  // MARK: - Loading

  async function load() {
    const response = await fetch(base + 'project.json', { cache: 'no-store' });
    if (!response.ok) {
      throw new Error('The project could not be read (' + response.status + ').');
    }

    const project = await response.json();
    const targets = project.targets || [];
    const stageJSON = targets.find(function (target) { return target.isStage; });
    if (!stageJSON) throw new Error('That project has no stage in it.');

    stage = makeTarget(stageJSON);
    const list = targets
      .filter(function (target) { return !target.isStage; })
      .map(function (target) { return makeTarget(target); });
    list.sort(function (a, b) { return a.layerOrder - b.layerOrder; });
    drawOrder = [stage].concat(list);

    await Promise.all(drawOrder.map(loadCostumes));

    startGreenFlag();
    statusLine.hidden = true;
  }

  async function loadCostumes(target) {
    await Promise.all(target.costumes.map(loadCostume));
  }

  async function loadCostume(costume) {
    const url = base + encodeURIComponent(costume.file);
    const image = await loadImage(url);
    if (!image) return;
    costume.image = image;

    if (costume.format === 'svg') {
      let design = null;
      try {
        const response = await fetch(url);
        if (response.ok) design = svgSize(await response.text());
      } catch (ignored) {
        // The image itself is enough when the text cannot be read.
      }
      costume.width = design ? design.width : image.naturalWidth || 96;
      costume.height = design ? design.height : image.naturalHeight || 96;
      costume.centerLeft = costume.centerX;
      costume.centerTop = costume.centerY;
      return;
    }

    // A bitmap says how many of its pixels go into one stage pixel, and its
    // rotation centre is measured in those pixels too.
    costume.width = (image.naturalWidth || 96) / costume.resolution;
    costume.height = (image.naturalHeight || 96) / costume.resolution;
    costume.centerLeft = costume.centerX / costume.resolution;
    costume.centerTop = costume.centerY / costume.resolution;
  }

  function loadImage(url) {
    return new Promise(function (resolve) {
      const image = new Image();
      image.onload = function () { resolve(image); };
      image.onerror = function () { resolve(null); };
      image.src = url;
    });
  }

  /// The size a costume is drawn at: the viewBox of the SVG when it has one,
  /// since its rotation centre is measured in those units.
  function svgSize(text) {
    const open = text.match(/<svg[^>]*>/i);
    if (!open) return null;
    const tag = open[0];

    const viewBox = tag.match(/viewBox\s*=\s*["']([^"']+)["']/i);
    if (viewBox) {
      const parts = viewBox[1].trim().split(/[\s,]+/).map(Number);
      if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
        return { width: parts[2], height: parts[3] };
      }
    }

    const width = tag.match(/\bwidth\s*=\s*["']([\d.]+)/i);
    const height = tag.match(/\bheight\s*=\s*["']([\d.]+)/i);
    if (width && height) {
      return { width: Number(width[1]), height: Number(height[1]) };
    }
    return null;
  }

  // MARK: - Drawing

  function draw() {
    context.setTransform(1, 0, 0, 1, 0, 0);
    context.clearRect(0, 0, STAGE_WIDTH, STAGE_HEIGHT);

    drawBackdrop();
    for (const target of drawOrder) {
      if (target === stage || !target.visible) continue;
      drawSprite(target);
    }
    drawBubbles();
  }

  function drawBackdrop() {
    const costume = currentCostume(stage);
    if (!costume || !costume.image) return;

    const scale = Math.max(STAGE_WIDTH / costume.width, STAGE_HEIGHT / costume.height);
    const width = costume.width * scale;
    const height = costume.height * scale;
    context.drawImage(
      costume.image,
      (STAGE_WIDTH - width) / 2,
      (STAGE_HEIGHT - height) / 2,
      width,
      height
    );
  }

  function drawSprite(target) {
    const costume = currentCostume(target);
    if (!costume || !costume.image) return;

    const scale = target.size / 100;
    context.save();
    context.translate(STAGE_WIDTH / 2 + target.x, STAGE_HEIGHT / 2 - target.y);

    if (target.rotationStyle === 'left-right') {
      if (target.direction > 90 || target.direction < -90) context.scale(-1, 1);
    } else if (target.rotationStyle !== "don't rotate") {
      context.rotate(((target.direction - 90) * Math.PI) / 180);
    }

    const ghost = Math.min(100, Math.max(0, target.effects.ghost || 0)) / 100;
    context.globalAlpha = 1 - ghost;

    const brightness = 100 + (target.effects.brightness || 0);
    const color = target.effects.color || 0;
    if (brightness !== 100 || color !== 0) {
      try {
        context.filter = 'brightness(' + brightness + '%) hue-rotate(' + color + 'deg)';
      } catch (ignored) {
        // A browser without canvas filters draws the plain costume.
      }
    }

    context.drawImage(
      costume.image,
      -costume.centerLeft * scale,
      -costume.centerTop * scale,
      costume.width * scale,
      costume.height * scale
    );
    context.restore();
  }

  function drawBubbles() {
    const shown = new Set();

    for (const target of drawOrder) {
      if (target === stage || !target.speech || !target.visible) continue;

      if (!target.bubble) {
        const bubble = document.createElement('div');
        overlay.appendChild(bubble);
        target.bubble = bubble;
      }

      const bubble = target.bubble;
      bubble.className = target.speechKind === 'think' ? 'bubble think' : 'bubble';
      bubble.textContent = target.speech;
      bubble.style.left = ((target.x + STAGE_WIDTH / 2) / STAGE_WIDTH) * 100 + '%';
      bubble.style.top = ((STAGE_HEIGHT / 2 - target.y) / STAGE_HEIGHT) * 100 + '%';
      bubble.hidden = false;
      shown.add(bubble);
    }

    for (const child of Array.from(overlay.children)) {
      if (!shown.has(child)) child.hidden = true;
    }
  }

  // MARK: - Running

  function hatIds(target, opcode, filter) {
    return Object.keys(target.blocks).filter(function (id) {
      const block = target.blocks[id];
      if (!block || block.opcode !== opcode) return false;
      return filter ? filter(block) : true;
    });
  }

  function startScript(target, hatId) {
    if (!target || target.deleted) return null;
    const hat = target.blocks[hatId];
    if (!hat) return null;

    const thread = {
      target: target,
      hatId: hatId,
      gen: null,
      done: false,
      frames: 0,
      promise: null,
      waitingFor: null,
      warp: 0,
      scopes: []
    };
    thread.gen = runHat(target, hat, thread);
    threads.push(thread);
    return thread;
  }

  function* runHat(target, hat, thread) {
    yield* sequence(hat.next, { target: target, thread: thread });
  }

  function* sequence(blockId, scriptContext) {
    let id = blockId;
    let guard = 0;
    while (id && guard++ < 100000) {
      const block = scriptContext.target.blocks[id];
      if (!block) return;
      yield* execute(block, id, scriptContext);
      id = block.next;
    }
  }

  function* substack(block, name, scriptContext) {
    const input = block.inputs && block.inputs[name];
    if (!input) return;
    const first = input[1];
    if (typeof first !== 'string') return;
    yield* sequence(first, scriptContext);
  }

  function stopAll() {
    for (const thread of threads) thread.done = true;
    threads = [];
  }

  function stopTarget(target) {
    for (const thread of threads) {
      if (thread.target === target) thread.done = true;
    }
    threads = threads.filter(function (thread) { return !thread.done; });
  }

  function startGreenFlag() {
    stopAll();

    for (const target of sprites()) {
      if (target.isClone) removeClone(target);
    }

    for (const target of [stage].concat(sprites())) {
      for (const id of hatIds(target, 'event_whenflagclicked')) {
        startScript(target, id);
      }
    }
  }

  function startBroadcast(name, scriptContext) {
    const started = [];
    const wanted = toStringValue(name).toLowerCase();
    if (!wanted) return started;

    for (const target of [stage].concat(sprites())) {
      const ids = hatIds(target, 'event_whenbroadcastreceived', function (block) {
        const field = block.fields && block.fields.BROADCAST_OPTION;
        return field && toStringValue(field[0]).toLowerCase() === wanted;
      });
      for (const id of ids) {
        const thread = startScript(target, id);
        if (thread) started.push(thread);
      }
    }
    return started;
  }

  function fireBackdropHat(name) {
    const wanted = toStringValue(name).toLowerCase();
    for (const target of [stage].concat(sprites())) {
      const ids = hatIds(target, 'event_whenbackdropswitchesto', function (block) {
        const field = block.fields && block.fields.BACKDROP;
        return field && toStringValue(field[0]).toLowerCase() === wanted;
      });
      for (const id of ids) startScript(target, id);
    }
  }

  function fireKeyHat(name) {
    const wanted = toStringValue(name).toLowerCase();
    for (const target of [stage].concat(sprites())) {
      const ids = hatIds(target, 'event_whenkeypressed', function (block) {
        const field = block.fields && block.fields.KEY_OPTION;
        if (!field) return false;
        const option = toStringValue(field[0]).toLowerCase();
        return option === wanted || option === 'any';
      });
      for (const id of ids) startScript(target, id);
    }
  }

  function fireClickHat(target, isStageClick) {
    const opcode = isStageClick ? 'event_whenstageclicked' : 'event_whenthisspriteclicked';
    for (const id of hatIds(target, opcode)) startScript(target, id);
  }

  function createClone(source) {
    if (!source || source.isStage || source.deleted) return null;
    cloneCount += 1;

    const clone = {
      id: source.id + '-clone-' + cloneCount,
      isStage: false,
      name: source.name,
      blocks: source.blocks,
      variables: {},
      lists: {},
      broadcasts: source.broadcasts,
      costumes: source.costumes,
      sounds: source.sounds,
      x: source.x,
      y: source.y,
      direction: source.direction,
      size: source.size,
      volume: source.volume,
      visible: true,
      rotationStyle: source.rotationStyle,
      costumeIndex: source.costumeIndex,
      layerOrder: source.layerOrder,
      effects: Object.assign(Object.create(null), source.effects),
      speech: '',
      speechKind: 'say',
      bubble: null,
      isClone: true,
      deleted: false
    };

    Object.keys(source.variables).forEach(function (id) {
      clone.variables[id] = { name: source.variables[id].name, value: source.variables[id].value };
    });
    Object.keys(source.lists).forEach(function (id) {
      clone.lists[id] = { name: source.lists[id].name, value: source.lists[id].value.slice() };
    });

    const index = drawOrder.indexOf(source);
    drawOrder.splice(index + 1, 0, clone);
    for (const id of hatIds(clone, 'control_start_as_clone')) startScript(clone, id);
    return clone;
  }

  function removeClone(clone) {
    if (!clone || !clone.isClone) return;
    clone.deleted = true;
    stopTarget(clone);

    const index = drawOrder.indexOf(clone);
    if (index >= 0) drawOrder.splice(index, 1);
    if (clone.bubble && clone.bubble.parentNode) clone.bubble.parentNode.removeChild(clone.bubble);
    clone.bubble = null;
  }

  // MARK: - Step

  function step() {
    frameIndex += 1;

    // `when timer > n` is checked once a second, as Scratch does.
    if (frameIndex % 30 === 0) fireTimerHats();

    for (const thread of threads.slice()) {
      if (thread.done) continue;
      advance(thread);
    }
    threads = threads.filter(function (thread) { return !thread.done; });
  }

  function fireTimerHats() {
    const elapsed = (performance.now() - timerStart) / 1000;
    for (const target of [stage].concat(sprites())) {
      const ids = hatIds(target, 'event_whengreaterthan', function (block) {
        const field = block.fields && block.fields.WHENGREATERTHANMENU;
        return field && toStringValue(field[0]).toUpperCase() === 'TIMER';
      });
      for (const id of ids) {
        const block = target.blocks[id];
        const limit = toNumber(inputValue({ target: target, thread: null }, block, 'VALUE'));
        if (elapsed > limit) startScript(target, id);
      }
    }
  }

  function advance(thread) {
    if (thread.waitingFor) {
      if (!thread.waitingFor.done) return;
      thread.waitingFor = null;
    }
    if (thread.promise) return;
    if (thread.frames > 0) {
      thread.frames -= 1;
      return;
    }

    let budget = thread.warp > 0 ? 20000 : 600;
    while (budget > 0 && !thread.done) {
      budget -= 1;

      let result;
      try {
        result = thread.gen.next();
      } catch (error) {
        console.error(error);
        thread.done = true;
        return;
      }

      if (result.done) {
        thread.done = true;
        return;
      }

      const value = result.value;
      if (!value) continue;

      if (value.yield) {
        thread.frames = 1;
        return;
      }
      if (value.frames) {
        thread.frames = value.frames;
        return;
      }
      if (value.promise) {
        thread.promise = value.promise;
        value.promise.then(
          function () { thread.promise = null; },
          function () { thread.promise = null; }
        );
        return;
      }
      if (value.waitingFor) {
        thread.waitingFor = value.waitingFor;
        return;
      }
      if (value.seconds) {
        thread.frames = Math.max(1, Math.round(value.seconds * 30));
        return;
      }
    }
  }

  // MARK: - Blocks

  function fieldOf(block, name) {
    const field = block.fields && block.fields[name];
    return field ? field[0] : undefined;
  }

  function variableEntry(scriptContext, field) {
    if (!field) return null;
    const target = scriptContext.target;
    const name = field[0];
    const id = field[1];

    if (id && target.variables[id]) return target.variables[id];
    if (id && stage && stage.variables[id]) return stage.variables[id];
    if (name) {
      const local = Object.values(target.variables).find(function (entry) {
        return entry.name === name;
      });
      if (local) return local;
      if (stage) {
        const global = Object.values(stage.variables).find(function (entry) {
          return entry.name === name;
        });
        if (global) return global;
      }
    }
    return null;
  }

  function listEntry(scriptContext, field) {
    if (!field) return null;
    const target = scriptContext.target;
    const name = field[0];
    const id = field[1];

    if (id && target.lists[id]) return target.lists[id];
    if (id && stage && stage.lists[id]) return stage.lists[id];
    if (name) {
      const local = Object.values(target.lists).find(function (entry) {
        return entry.name === name;
      });
      if (local) return local;
      if (stage) {
        const global = Object.values(stage.lists).find(function (entry) {
          return entry.name === name;
        });
        if (global) return global;
      }
    }
    return null;
  }

  function resolveLiteral(scriptContext, literal) {
    const type = literal[0];
    const value = literal[1];
    if (type === 12) {
      const entry = variableEntry(scriptContext, [value, literal[2]]);
      return entry ? entry.value : 0;
    }
    if (type === 13) {
      const entry = listEntry(scriptContext, [value, literal[2]]);
      return entry ? entry.value : [];
    }
    return value;
  }

  function resolveInput(scriptContext, input) {
    if (!input) return undefined;
    const primary = input[1];
    if (Array.isArray(primary)) return resolveLiteral(scriptContext, primary);
    if (typeof primary === 'string') return report(scriptContext, primary);
    return undefined;
  }

  function inputValue(scriptContext, block, name) {
    return resolveInput(scriptContext, block.inputs && block.inputs[name]);
  }

  function literalInput(scriptContext, block, name) {
    const input = block.inputs && block.inputs[name];
    if (!input) return undefined;
    const primary = input[1];
    return Array.isArray(primary) ? resolveLiteral(scriptContext, primary) : undefined;
  }

  function findDefinition(target, proccode) {
    const ids = hatIds(target, 'procedures_definition');
    for (const id of ids) {
      const block = target.blocks[id];
      const input = block.inputs && block.inputs.custom_block;
      if (!input) continue;
      const prototype = target.blocks[input[1]];
      const mutation = prototype && prototype.mutation;
      if (mutation && mutation.proccode === proccode) return block;
    }
    return null;
  }

  function parseArguments(text) {
    if (!text) return [];
    try {
      const value = JSON.parse(text);
      return Array.isArray(value) ? value : [];
    } catch (error) {
      return [];
    }
  }

  function argumentValue(scriptContext, name) {
    const thread = scriptContext.thread;
    if (thread) {
      for (let index = thread.scopes.length - 1; index >= 0; index -= 1) {
        const scope = thread.scopes[index];
        if (Object.prototype.hasOwnProperty.call(scope, name)) return scope[name];
      }
    }
    return '';
  }

  function* loopRest(thread, iteration) {
    if (!thread.warp) {
      yield { yield: true };
      return;
    }
    if (iteration % 400 === 0) yield { yield: true };
  }

  function directionWrap(value) {
    const wrapped = (((value + 180) % 360) + 360) % 360 - 180;
    return wrapped === -180 ? 180 : wrapped;
  }

  function spriteWidth(target) {
    const costume = currentCostume(target);
    return costume ? costume.width * (target.size / 100) : 0;
  }

  function spriteHeight(target) {
    const costume = currentCostume(target);
    return costume ? costume.height * (target.size / 100) : 0;
  }

  function fence(target) {
    const halfWidth = spriteWidth(target) / 2;
    const halfHeight = spriteHeight(target) / 2;

    const left = -STAGE_WIDTH / 2 + halfWidth;
    const right = STAGE_WIDTH / 2 - halfWidth;
    target.x = left > right ? 0 : Math.max(left, Math.min(right, target.x));

    const bottom = -STAGE_HEIGHT / 2 + halfHeight;
    const top = STAGE_HEIGHT / 2 - halfHeight;
    target.y = bottom > top ? 0 : Math.max(bottom, Math.min(top, target.y));
  }

  function destination(scriptContext, target, inputName, block) {
    const name = toStringValue(inputValue(scriptContext, block, inputName));
    const lower = name.toLowerCase();

    if (lower === '_mouse_') return { x: pointerX, y: pointerY };
    if (lower === '_random_') {
      return {
        x: Math.round(Math.random() * (STAGE_WIDTH - 2) - (STAGE_WIDTH / 2 - 1)),
        y: Math.round(Math.random() * (STAGE_HEIGHT - 2) - (STAGE_HEIGHT / 2 - 1))
      };
    }

    const sprite = findSprite(name);
    return sprite ? { x: sprite.x, y: sprite.y } : { x: target.x, y: target.y };
  }

  function goTo(target, x, y) {
    target.x = x;
    target.y = y;
    fence(target);
  }

  function setCostume(target, value) {
    if (!target.costumes.length) return;
    const text = toStringValue(value);
    const number = Number(text);

    let index = target.costumeIndex;
    if (text.trim() !== '' && !isNaN(number)) {
      index = Math.round(number) - 1;
    } else {
      const found = target.costumes.findIndex(function (costume) {
        return costume.name.toLowerCase() === text.toLowerCase();
      });
      if (found >= 0) index = found;
    }

    target.costumeIndex = Math.max(0, Math.min(target.costumes.length - 1, index));
  }

  function setBackdrop(value) {
    const previous = currentCostume(stage);
    setCostume(stage, value);
    const now = currentCostume(stage);
    if (now && (!previous || now.name !== previous.name)) fireBackdropHat(now.name);
  }

  function listIndex(list, value) {
    const text = toStringValue(value).toLowerCase();
    if (text === 'last') return list.length;
    if (text === 'random' || text === 'any') {
      return list.length ? Math.floor(Math.random() * list.length) + 1 : 0;
    }
    const number = Number(text);
    return isNaN(number) ? 0 : Math.round(number);
  }

  function* execute(block, id, scriptContext) {
    const target = scriptContext.target;
    const thread = scriptContext.thread;
    const opcode = block.opcode;

    const number = function (name) {
      return toNumber(inputValue(scriptContext, block, name));
    };
    const text = function (name) {
      return toStringValue(inputValue(scriptContext, block, name));
    };
    const flag = function (name) {
      return toBoolean(inputValue(scriptContext, block, name));
    };
    const field = function (name) {
      return fieldOf(block, name);
    };

    switch (opcode) {
      // ---- Events
      case 'event_broadcast': {
        startBroadcast(text('BROADCAST_INPUT'), scriptContext);
        return;
      }
      case 'event_broadcastandwait': {
        const started = startBroadcast(text('BROADCAST_INPUT'), scriptContext);
        if (started.length) yield { waitingFor: started[started.length - 1] };
        return;
      }

      // ---- Control
      case 'control_wait': {
        yield { seconds: Math.max(0, number('DURATION')) };
        return;
      }
      case 'control_repeat': {
        const times = Math.round(number('TIMES'));
        for (let index = 0; index < times; index += 1) {
          yield* substack(block, 'SUBSTACK', scriptContext);
          yield* loopRest(thread, index);
        }
        return;
      }
      case 'control_forever': {
        let index = 0;
        while (!thread.done) {
          yield* substack(block, 'SUBSTACK', scriptContext);
          yield* loopRest(thread, index);
          index += 1;
        }
        return;
      }
      case 'control_if': {
        if (flag('CONDITION')) yield* substack(block, 'SUBSTACK', scriptContext);
        return;
      }
      case 'control_if_else': {
        yield* substack(block, flag('CONDITION') ? 'SUBSTACK' : 'SUBSTACK2', scriptContext);
        return;
      }
      case 'control_wait_until': {
        while (!flag('CONDITION')) yield { yield: true };
        return;
      }
      case 'control_repeat_until': {
        let index = 0;
        while (!flag('CONDITION')) {
          yield* substack(block, 'SUBSTACK', scriptContext);
          yield* loopRest(thread, index);
          index += 1;
        }
        return;
      }
      case 'control_stop': {
        const option = toStringValue(field('STOP_OPTION'));
        if (option === 'all') {
          stopAll();
          return;
        }
        if (option === 'other scripts in sprite' || option === 'other scripts in stage') {
          for (const other of threads) {
            if (other !== thread && other.target === target) other.done = true;
          }
          return;
        }
        thread.done = true;
        return;
      }
      case 'control_create_clone_of': {
        const name = toStringValue(inputValue(scriptContext, block, 'CLONE_OPTION'));
        const source = name === '_myself_' ? target : findSprite(name);
        if (source && !source.isStage) createClone(source);
        return;
      }
      case 'control_delete_this_clone': {
        if (target.isClone) removeClone(target);
        thread.done = true;
        return;
      }

      // ---- Motion
      case 'motion_movesteps': {
        const steps = number('STEPS');
        const radians = (target.direction * Math.PI) / 180;
        target.x += Math.sin(radians) * steps;
        target.y += Math.cos(radians) * steps;
        fence(target);
        return;
      }
      case 'motion_turnright': {
        target.direction = directionWrap(target.direction + number('DEGREES'));
        return;
      }
      case 'motion_turnleft': {
        target.direction = directionWrap(target.direction - number('DEGREES'));
        return;
      }
      case 'motion_goto': {
        const point = destination(scriptContext, target, 'TO', block);
        goTo(target, point.x, point.y);
        return;
      }
      case 'motion_gotoxy': {
        goTo(target, number('X'), number('Y'));
        return;
      }
      case 'motion_glideto': {
        const point = destination(scriptContext, target, 'TO', block);
        const seconds = Math.max(0, number('SECS'));
        yield* glide(target, point.x, point.y, seconds);
        return;
      }
      case 'motion_glidesecstoxy': {
        const seconds = Math.max(0, number('SECS'));
        yield* glide(target, number('X'), number('Y'), seconds);
        return;
      }
      case 'motion_pointindirection': {
        target.direction = directionWrap(number('DIRECTION'));
        return;
      }
      case 'motion_pointtowards': {
        const point = destination(scriptContext, target, 'TOWARDS', block);
        const dx = point.x - target.x;
        const dy = point.y - target.y;
        if (dx !== 0 || dy !== 0) {
          target.direction = directionWrap(90 - (Math.atan2(dy, dx) * 180) / Math.PI);
        }
        return;
      }
      case 'motion_changexby': {
        target.x += number('DX');
        fence(target);
        return;
      }
      case 'motion_setx': {
        target.x = number('X');
        fence(target);
        return;
      }
      case 'motion_changeyby': {
        target.y += number('DY');
        fence(target);
        return;
      }
      case 'motion_sety': {
        target.y = number('Y');
        fence(target);
        return;
      }
      case 'motion_ifonedgebounce': {
        bounce(target);
        return;
      }
      case 'motion_setrotationstyle': {
        target.rotationStyle = toStringValue(field('STYLE')) || 'all around';
        return;
      }

      // ---- Looks
      case 'looks_sayforsecs': {
        target.speechKind = 'say';
        target.speech = text('MESSAGE');
        yield { seconds: Math.max(0, number('SECS')) };
        target.speech = '';
        return;
      }
      case 'looks_say': {
        target.speechKind = 'say';
        target.speech = text('MESSAGE');
        return;
      }
      case 'looks_thinkforsecs': {
        target.speechKind = 'think';
        target.speech = text('MESSAGE');
        yield { seconds: Math.max(0, number('SECS')) };
        target.speech = '';
        return;
      }
      case 'looks_think': {
        target.speechKind = 'think';
        target.speech = text('MESSAGE');
        return;
      }
      case 'looks_show': {
        target.visible = true;
        return;
      }
      case 'looks_hide': {
        target.visible = false;
        return;
      }
      case 'looks_switchcostumeto': {
        setCostume(target, inputValue(scriptContext, block, 'COSTUME'));
        return;
      }
      case 'looks_nextcostume': {
        if (target.costumes.length) {
          target.costumeIndex = (target.costumeIndex + 1) % target.costumes.length;
        }
        return;
      }
      case 'looks_switchbackdropto': {
        setBackdrop(inputValue(scriptContext, block, 'BACKDROP'));
        return;
      }
      case 'looks_switchbackdroptoandwait': {
        setBackdrop(inputValue(scriptContext, block, 'BACKDROP'));
        yield { yield: true };
        return;
      }
      case 'looks_nextbackdrop': {
        if (stage.costumes.length) {
          const index = (stage.costumeIndex + 1) % stage.costumes.length;
          setBackdrop(index + 1);
        }
        return;
      }
      case 'looks_changesizeby': {
        target.size = Math.max(0, target.size + number('CHANGE'));
        return;
      }
      case 'looks_setsizeto': {
        target.size = Math.max(0, number('SIZE'));
        return;
      }
      case 'looks_changeeffectby': {
        const name = toStringValue(field('EFFECT')).toLowerCase();
        target.effects[name] = (target.effects[name] || 0) + number('CHANGE');
        return;
      }
      case 'looks_seteffectto': {
        const name = toStringValue(field('EFFECT')).toLowerCase();
        target.effects[name] = number('VALUE');
        return;
      }
      case 'looks_cleargraphiceffects': {
        target.effects = Object.create(null);
        return;
      }
      case 'looks_gotofrontback': {
        moveLayer(target, toStringValue(field('FRONT_BACK')) === 'back' ? 'back' : 'front');
        return;
      }
      case 'looks_goforwardbackward': {
        const amount = Math.round(number('NUM'));
        const direction = toStringValue(field('FORWARD_BACKWARD')) === 'backward' ? -1 : 1;
        moveLayers(target, amount * direction);
        return;
      }

      // ---- Sound
      case 'sound_playuntildone': {
        const name = toStringValue(inputValue(scriptContext, block, 'SOUND_MENU'));
        const playing = playSound(target, name);
        if (playing) yield { promise: playing };
        return;
      }
      case 'sound_play': {
        const name = toStringValue(inputValue(scriptContext, block, 'SOUND_MENU'));
        playSound(target, name);
        return;
      }
      case 'sound_stopallsounds': {
        stopSounds();
        return;
      }
      case 'sound_changevolumeby': {
        target.volume = Math.min(100, Math.max(0, target.volume + number('VOLUME')));
        return;
      }
      case 'sound_setvolumeto': {
        target.volume = Math.min(100, Math.max(0, number('VOLUME')));
        return;
      }
      case 'sound_changeeffectby':
      case 'sound_seteffectto':
        return;

      // ---- Sensing
      case 'sensing_askandwait': {
        const question = text('QUESTION');
        yield { promise: ask(question) };
        return;
      }
      case 'sensing_resettimer': {
        timerStart = performance.now();
        return;
      }

      // ---- Data
      case 'data_setvariableto': {
        const entry = variableEntry(scriptContext, block.fields && block.fields.VARIABLE);
        if (entry) entry.value = inputValue(scriptContext, block, 'VALUE');
        return;
      }
      case 'data_changevariableby': {
        const entry = variableEntry(scriptContext, block.fields && block.fields.VARIABLE);
        if (entry) entry.value = toNumber(entry.value) + number('VALUE');
        return;
      }
      case 'data_addtolist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (entry) entry.value.push(inputValue(scriptContext, block, 'ITEM'));
        return;
      }
      case 'data_deleteoflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return;
        const option = inputValue(scriptContext, block, 'INDEX');
        if (toStringValue(option).toLowerCase() === 'all') {
          entry.value.length = 0;
          return;
        }
        const index = listIndex(entry.value, option);
        if (index >= 1 && index <= entry.value.length) entry.value.splice(index - 1, 1);
        return;
      }
      case 'data_deletealloflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (entry) entry.value.length = 0;
        return;
      }
      case 'data_insertatlist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return;
        const index = listIndex(entry.value, inputValue(scriptContext, block, 'INDEX'));
        const item = inputValue(scriptContext, block, 'ITEM');
        if (toStringValue(inputValue(scriptContext, block, 'INDEX')).toLowerCase() === 'last') {
          entry.value.push(item);
        } else if (index >= 1 && index <= entry.value.length + 1) {
          entry.value.splice(index - 1, 0, item);
        }
        return;
      }
      case 'data_replaceitemoflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return;
        const index = listIndex(entry.value, inputValue(scriptContext, block, 'INDEX'));
        if (index >= 1 && index <= entry.value.length) {
          entry.value[index - 1] = inputValue(scriptContext, block, 'ITEM');
        }
        return;
      }
      case 'data_showvariable':
      case 'data_hidevariable':
      case 'data_showlist':
      case 'data_hidelist':
        return;

      // ---- Custom blocks
      case 'procedures_call': {
        const mutation = block.mutation || {};
        const definition = findDefinition(target, mutation.proccode);
        if (!definition) return;

        const custom = definition.inputs && definition.inputs.custom_block;
        const prototype = custom ? target.blocks[custom[1]] : null;
        const prototypeMutation = (prototype && prototype.mutation) || {};

        const ids = parseArguments(prototypeMutation.argumentids);
        const names = parseArguments(prototypeMutation.argumentnames);
        const scope = Object.create(null);
        ids.forEach(function (argId, index) {
          scope[names[index]] = inputValue(scriptContext, block, argId);
        });

        const warp = prototypeMutation.warp === true || prototypeMutation.warp === 'true';
        if (warp) thread.warp += 1;
        thread.scopes.push(scope);

        try {
          yield* sequence(definition.next, scriptContext);
        } finally {
          thread.scopes.pop();
          if (warp) thread.warp = Math.max(0, thread.warp - 1);
        }
        return;
      }

      default:
        return;
    }
  }

  function* glide(target, x, y, seconds) {
    const startX = target.x;
    const startY = target.y;
    const frames = Math.max(1, Math.round(seconds * 30));

    for (let index = 1; index <= frames; index += 1) {
      target.x = startX + (x - startX) * (index / frames);
      target.y = startY + (y - startY) * (index / frames);
      yield { yield: true };
    }
    goTo(target, x, y);
  }

  function bounce(target) {
    const halfWidth = spriteWidth(target) / 2;
    const halfHeight = spriteHeight(target) / 2;

    const left = -STAGE_WIDTH / 2 + halfWidth;
    const right = STAGE_WIDTH / 2 - halfWidth;
    const bottom = -STAGE_HEIGHT / 2 + halfHeight;
    const top = STAGE_HEIGHT / 2 - halfHeight;

    if (target.x > right || target.x < left) {
      target.direction = directionWrap(180 - target.direction);
      target.x = Math.max(left, Math.min(right, target.x));
    }
    if (target.y > top || target.y < bottom) {
      target.direction = directionWrap(-target.direction);
      target.y = Math.max(bottom, Math.min(top, target.y));
    }
  }

  function moveLayer(target, where) {
    const index = drawOrder.indexOf(target);
    if (index < 0) return;
    drawOrder.splice(index, 1);
    if (where === 'front') drawOrder.push(target);
    else drawOrder.splice(1, 0, target);
  }

  function moveLayers(target, amount) {
    const index = drawOrder.indexOf(target);
    if (index < 0) return;
    const to = Math.max(1, Math.min(drawOrder.length - 1, index + amount));
    if (to === index) return;
    drawOrder.splice(index, 1);
    drawOrder.splice(to, 0, target);
  }

  // MARK: - Reporters

  function report(scriptContext, blockId) {
    const target = scriptContext.target;
    const block = target.blocks[blockId];
    if (!block) return undefined;

    const opcode = block.opcode;
    const number = function (name) {
      return toNumber(inputValue(scriptContext, block, name));
    };
    const text = function (name) {
      return toStringValue(inputValue(scriptContext, block, name));
    };
    const flag = function (name) {
      return toBoolean(inputValue(scriptContext, block, name));
    };
    const field = function (name) {
      return fieldOf(block, name);
    };

    switch (opcode) {
      // Menus
      case 'looks_costume':
      case 'looks_backdrops':
      case 'sound_sounds_menu':
      case 'motion_goto_menu':
      case 'motion_glideto_menu':
      case 'motion_pointtowards_menu':
      case 'sensing_keyoptions':
      case 'sensing_touchingobjectmenu':
      case 'sensing_distancetomenu':
      case 'sensing_of_object_menu':
      case 'control_create_clone_of_menu':
      case 'event_broadcast_menu':
        return field(Object.keys(block.fields || {})[0]) || '';

      // Motion
      case 'motion_xposition':
        return target.x;
      case 'motion_yposition':
        return target.y;
      case 'motion_direction':
        return target.direction;

      // Looks
      case 'looks_size':
        return target.size;
      case 'looks_costumenumbername': {
        const option = toStringValue(field('NUMBER_NAME')).toLowerCase();
        if (option === 'name') {
          const costume = currentCostume(target);
          return costume ? costume.name : '';
        }
        return Math.round(target.costumeIndex) + 1;
      }
      case 'looks_backdropnumbername': {
        const option = toStringValue(field('NUMBER_NAME')).toLowerCase();
        if (option === 'name') {
          const costume = currentCostume(stage);
          return costume ? costume.name : '';
        }
        return Math.round(stage.costumeIndex) + 1;
      }

      // Sound
      case 'sound_volume':
        return target.volume;

      // Sensing
      case 'sensing_answer':
        return answerValue;
      case 'sensing_keypressed': {
        const key = text('KEY_OPTION').toLowerCase();
        if (key === 'any') return keysDown.size > 0;
        return keysDown.has(key);
      }
      case 'sensing_mousedown':
        return pointerDown;
      case 'sensing_mousex':
        return pointerX;
      case 'sensing_mousey':
        return pointerY;
      case 'sensing_timer':
        return (performance.now() - timerStart) / 1000;
      case 'sensing_dayssince2000': {
        const start = Date.UTC(2000, 0, 1);
        return (Date.now() - start) / 86400000;
      }
      case 'sensing_username':
        return 'player';
      case 'sensing_current': {
        const option = toStringValue(field('CURRENTMENU')).toUpperCase();
        const now = new Date();
        switch (option) {
          case 'YEAR': return now.getFullYear();
          case 'MONTH': return now.getMonth() + 1;
          case 'DATE': return now.getDate();
          case 'DAYOFWEEK': return now.getDay() + 1;
          case 'HOUR': return now.getHours();
          case 'MINUTE': return now.getMinutes();
          case 'SECOND': return now.getSeconds();
          default: return 0;
        }
      }
      case 'sensing_of': {
        const property = toStringValue(field('PROPERTY')).toLowerCase();
        const objectName = toStringValue(inputValue(scriptContext, block, 'OBJECT'));
        const source = objectName.toLowerCase() === '_stage_' ? stage : findSprite(objectName);
        if (!source) return 0;

        switch (property) {
          case 'x position': return source.x;
          case 'y position': return source.y;
          case 'direction': return source.direction;
          case 'costume #': return Math.round(source.costumeIndex) + 1;
          case 'costume name': {
            const costume = currentCostume(source);
            return costume ? costume.name : '';
          }
          case 'size': return source.size;
          case 'volume': return source.volume;
          case 'backdrop #': return Math.round(stage.costumeIndex) + 1;
          case 'backdrop name': {
            const costume = currentCostume(stage);
            return costume ? costume.name : '';
          }
          default: return 0;
        }
      }
      case 'sensing_touchingobject': {
        const name = text('TOUCHINGOBJECTMENU');
        if (name.toLowerCase() === '_edge_') return atEdge(target);
        const other = name.toLowerCase() === '_mouse_'
          ? { x: pointerX, y: pointerY, halfWidth: 1, halfHeight: 1 }
          : findSprite(name);
        return other ? overlaps(target, other) : false;
      }
      case 'sensing_distanceto': {
        const name = text('DISTANCETOMENU');
        const point = name.toLowerCase() === '_mouse_'
          ? { x: pointerX, y: pointerY }
          : (findSprite(name) || { x: target.x, y: target.y });
        return Math.round(Math.hypot(point.x - target.x, point.y - target.y) * 100) / 100;
      }
      case 'sensing_touchingcolor':
      case 'sensing_coloristouchingcolor':
        return false;

      // Operators
      case 'operator_add':
        return number('NUM1') + number('NUM2');
      case 'operator_subtract':
        return number('NUM1') - number('NUM2');
      case 'operator_multiply':
        return number('NUM1') * number('NUM2');
      case 'operator_divide': {
        const divisor = number('NUM2');
        return divisor === 0 ? Infinity : number('NUM1') / divisor;
      }
      case 'operator_random': {
        const from = number('FROM');
        const to = number('TO');
        const low = Math.min(from, to);
        const high = Math.max(from, to);
        if (Number.isInteger(from) && Number.isInteger(to)) {
          return Math.floor(Math.random() * (high - low + 1)) + low;
        }
        return Math.random() * (high - low) + low;
      }
      case 'operator_gt':
        return compareValues(inputValue(scriptContext, block, 'OPERAND1'), inputValue(scriptContext, block, 'OPERAND2')) > 0;
      case 'operator_lt':
        return compareValues(inputValue(scriptContext, block, 'OPERAND1'), inputValue(scriptContext, block, 'OPERAND2')) < 0;
      case 'operator_equals':
        return compareValues(inputValue(scriptContext, block, 'OPERAND1'), inputValue(scriptContext, block, 'OPERAND2')) === 0;
      case 'operator_and':
        return flag('OPERAND1') && flag('OPERAND2');
      case 'operator_or':
        return flag('OPERAND1') || flag('OPERAND2');
      case 'operator_not':
        return !flag('OPERAND');
      case 'operator_join':
        return text('STRING1') + text('STRING2');
      case 'operator_letter_of': {
        const index = Math.round(number('LETTER'));
        const string = text('STRING');
        if (index < 1 || index > string.length) return '';
        return string[index - 1];
      }
      case 'operator_length':
        return text('STRING').length;
      case 'operator_contains':
        return text('STRING1').toLowerCase().includes(text('STRING2').toLowerCase());
      case 'operator_mod': {
        const divisor = number('NUM2');
        if (divisor === 0) return NaN;
        return number('NUM1') % divisor;
      }
      case 'operator_round':
        return Math.round(number('NUM'));
      case 'operator_mathop': {
        const value = number('NUM');
        switch (toStringValue(field('OPERATOR')).toLowerCase()) {
          case 'abs': return Math.abs(value);
          case 'floor': return Math.floor(value);
          case 'ceiling': return Math.ceil(value);
          case 'sqrt': return Math.sqrt(value);
          case 'sin': return Math.sin((value * Math.PI) / 180);
          case 'cos': return Math.cos((value * Math.PI) / 180);
          case 'tan': return Math.tan((value * Math.PI) / 180);
          case 'asin': return (Math.asin(value) * 180) / Math.PI;
          case 'acos': return (Math.acos(value) * 180) / Math.PI;
          case 'atan': return (Math.atan(value) * 180) / Math.PI;
          case 'ln': return Math.log(value);
          case 'log': return Math.log(value) / Math.LN10;
          case 'e ^': return Math.exp(value);
          case '10 ^': return Math.pow(10, value);
          default: return 0;
        }
      }

      // Data
      case 'data_variable': {
        const entry = variableEntry(scriptContext, block.fields && block.fields.VARIABLE);
        return entry ? entry.value : 0;
      }
      case 'data_listcontents': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        return entry ? entry.value.join('') : '';
      }
      case 'data_itemoflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return '';
        const index = listIndex(entry.value, inputValue(scriptContext, block, 'INDEX'));
        if (index < 1 || index > entry.value.length) return '';
        return entry.value[index - 1];
      }
      case 'data_itemnumoflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return 0;
        const item = toStringValue(inputValue(scriptContext, block, 'ITEM')).toLowerCase();
        const index = entry.value.findIndex(function (value) {
          return toStringValue(value).toLowerCase() === item;
        });
        return index + 1;
      }
      case 'data_lengthoflist': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        return entry ? entry.value.length : 0;
      }
      case 'data_listcontainsitem': {
        const entry = listEntry(scriptContext, block.fields && block.fields.LIST);
        if (!entry) return false;
        const item = toStringValue(inputValue(scriptContext, block, 'ITEM')).toLowerCase();
        return entry.value.some(function (value) {
          return toStringValue(value).toLowerCase() === item;
        });
      }

      // Custom block arguments
      case 'argument_reporter_string_number':
      case 'argument_reporter_boolean': {
        const name = toStringValue(field('VALUE'));
        const value = argumentValue(scriptContext, name);
        return opcode === 'argument_reporter_boolean' ? toBoolean(value) : value;
      }

      default:
        return undefined;
    }
  }

  function boundingBox(target) {
    const halfWidth = spriteWidth(target) / 2;
    const halfHeight = spriteHeight(target) / 2;
    return {
      left: target.x - halfWidth,
      right: target.x + halfWidth,
      bottom: target.y - halfHeight,
      top: target.y + halfHeight
    };
  }

  function overlaps(target, other) {
    const a = boundingBox(target);
    const b = other.halfWidth !== undefined
      ? {
        left: other.x - other.halfWidth,
        right: other.x + other.halfWidth,
        bottom: other.y - other.halfHeight,
        top: other.y + other.halfHeight
      }
      : boundingBox(other);

    return a.left < b.right && a.right > b.left && a.bottom < b.top && a.top > b.bottom;
  }

  function atEdge(target) {
    const box = boundingBox(target);
    return box.left <= -STAGE_WIDTH / 2 || box.right >= STAGE_WIDTH / 2
      || box.bottom <= -STAGE_HEIGHT / 2 || box.top >= STAGE_HEIGHT / 2;
  }

  // MARK: - Sound

  let audioContext = null;
  let playing = new Set();

  function audio() {
    if (!audioContext) {
      const Audio = window.AudioContext || window.webkitAudioContext;
      audioContext = new Audio();
    }
    return audioContext;
  }

  function bufferFor(target, name) {
    const sound = target.sounds.find(function (entry) {
      return entry.name.toLowerCase() === name.toLowerCase();
    });
    if (!sound) return null;
    if (!sound.promise) {
      const url = base + encodeURIComponent(sound.file);
      sound.promise = fetch(url)
        .then(function (response) {
          if (!response.ok) throw new Error('missing');
          return response.arrayBuffer();
        })
        .then(function (buffer) { return audio().decodeAudioData(buffer); })
        .catch(function () { return null; });
    }
    return sound.promise;
  }

  function playSound(target, name) {
    const promise = bufferFor(target, name);
    if (!promise) return null;

    let source = null;
    const done = promise.then(function (buffer) {
      if (!buffer) return;
      const ctx = audio();
      source = ctx.createBufferSource();
      source.buffer = buffer;
      const gain = ctx.createGain();
      gain.gain.value = target.volume / 100;
      source.connect(gain);
      gain.connect(ctx.destination);

      return new Promise(function (resolve) {
        source.onended = function () {
          playing.delete(source);
          resolve();
        };
        playing.add(source);
        source.start(0);
      });
    }).catch(function () { return null; });

    return done;
  }

  function stopSounds() {
    for (const source of playing) {
      try {
        source.stop();
      } catch (ignored) {
        // A source that already ended throws; it is gone either way.
      }
    }
    playing = new Set();
  }

  // MARK: - Ask

  function ask(question) {
    askQuestion.textContent = toStringValue(question);
    askForm.hidden = false;
    askInput.value = '';
    askInput.focus();

    return new Promise(function (resolve) {
      pendingAsk = function () {
        askForm.hidden = true;
        pendingAsk = null;
        resolve();
      };
    });
  }

  askForm.addEventListener('submit', function (event) {
    event.preventDefault();
    answerValue = askInput.value;
    askInput.blur();
    if (pendingAsk) pendingAsk();
  });

  // MARK: - Pointer and keys

  function stagePoint(event) {
    const rect = canvas.getBoundingClientRect();
    if (!rect.width || !rect.height) return { x: 0, y: 0 };
    return {
      x: ((event.clientX - rect.left) / rect.width) * STAGE_WIDTH - STAGE_WIDTH / 2,
      y: STAGE_HEIGHT / 2 - ((event.clientY - rect.top) / rect.height) * STAGE_HEIGHT
    };
  }

  function spriteAt(x, y) {
    const list = drawOrder.slice(1).reverse();
    for (const target of list) {
      if (!target.visible) continue;
      if (inside(target, x, y)) return target;
    }
    return null;
  }

  function inside(target, x, y) {
    const costume = currentCostume(target);
    if (!costume) return false;

    const scale = target.size / 100;
    const width = costume.width * scale;
    const height = costume.height * scale;
    const centerX = costume.centerLeft * scale;
    const centerY = costume.centerTop * scale;

    let localX = x - target.x;
    let localY = y - target.y;

    if (target.rotationStyle === 'left-right') {
      if (target.direction > 90 || target.direction < -90) localX = -localX;
    } else if (target.rotationStyle !== "don't rotate") {
      const angle = ((target.direction - 90) * Math.PI) / 180;
      const cos = Math.cos(-angle);
      const sin = Math.sin(-angle);
      const rotatedX = localX * cos - localY * sin;
      const rotatedY = localX * sin + localY * cos;
      localX = rotatedX;
      localY = rotatedY;
    }

    return localX >= -centerX && localX <= width - centerX
      && localY >= -centerY && localY <= height - centerY;
  }

  canvas.addEventListener('pointerdown', function (event) {
    const point = stagePoint(event);
    pointerDown = true;
    pointerX = point.x;
    pointerY = point.y;

    const clicked = spriteAt(point.x, point.y);
    if (clicked) fireClickHat(clicked, false);
    else fireClickHat(stage, true);
  });

  canvas.addEventListener('pointermove', function (event) {
    const point = stagePoint(event);
    pointerX = point.x;
    pointerY = point.y;
  });

  window.addEventListener('pointerup', function () {
    pointerDown = false;
  });

  canvas.addEventListener('pointercancel', function () {
    pointerDown = false;
  });

  function keyName(event) {
    switch (event.key) {
      case ' ':
        return 'space';
      case 'ArrowUp':
        return 'up arrow';
      case 'ArrowDown':
        return 'down arrow';
      case 'ArrowLeft':
        return 'left arrow';
      case 'ArrowRight':
        return 'right arrow';
      case 'Enter':
        return 'enter';
      default:
        break;
    }
    if (event.key && event.key.length === 1) return event.key.toLowerCase();
    return '';
  }

  window.addEventListener('keydown', function (event) {
    if (pendingAsk) return;
    const name = keyName(event);
    if (!name) return;

    if (name !== 'enter' && name !== 'space') {
      // The arrows and space scroll a page; inside a game they belong to it.
      event.preventDefault();
    }

    const fresh = !keysDown.has(name);
    keysDown.add(name);
    if (fresh) fireKeyHat(name);
  });

  window.addEventListener('keyup', function (event) {
    const name = keyName(event);
    if (name) keysDown.delete(name);
  });

  window.addEventListener('blur', function () {
    keysDown.clear();
    pointerDown = false;
  });

  // MARK: - Loop

  let lastStep = 0;

  function frameLoop(now) {
    if (!lastStep) lastStep = now;

    let steps = 0;
    while (now - lastStep >= STEP_MS && steps < 4) {
      lastStep += STEP_MS;
      step();
      steps += 1;
    }
    if (now - lastStep > 1000) lastStep = now;

    draw();
    requestAnimationFrame(frameLoop);
  }

  function fail(error) {
    statusLine.hidden = false;
    statusLine.textContent = (error && error.message) || 'The project could not be run.';
    console.error(error);
  }

  load()
    .then(function () { requestAnimationFrame(frameLoop); })
    .catch(fail);
})();
