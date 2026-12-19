// Мост «страница ↔ iPhone» для приложения K-Диагност.
// Даёт странице navigator.bluetooth (как в Chrome), а ещё «Поделиться» и копирование,
// но работает через родной Bluetooth айфона. Сама страница (index.html) не меняется.
(function () {
  'use strict';
  if (window.__knative) return;
  var H = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.knative;
  if (!H) return;

  var seq = 0, pending = {};
  function call(cmd, args) {
    return new Promise(function (res, rej) {
      var id = ++seq;
      pending[id] = { res: res, rej: rej };
      var m = { id: id, cmd: cmd };
      if (args) for (var k in args) m[k] = args[k];
      H.postMessage(m);
    });
  }
  function err(name, msg) {
    var e;
    try { e = new DOMException(msg, name); } catch (x) { e = new Error(msg); e.name = name; }
    return e;
  }
  function canon(u) {
    if (typeof u === 'number') u = u.toString(16);
    u = String(u).toLowerCase();
    if (/^[0-9a-f]{1,4}$/.test(u)) return ('0000' + u).slice(-4).padStart(8, '0') + '-0000-1000-8000-00805f9b34fb';
    if (/^[0-9a-f]{8}$/.test(u)) return u + '-0000-1000-8000-00805f9b34fb';
    return u;
  }
  function toB64(src) {
    var u = src instanceof ArrayBuffer ? new Uint8Array(src) : new Uint8Array(src.buffer, src.byteOffset, src.byteLength);
    var s = '';
    for (var i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000));
    return btoa(s);
  }
  function fromB64(b) {
    var s = atob(b || ''), u = new Uint8Array(s.length);
    for (var i = 0; i < s.length; i++) u[i] = s.charCodeAt(i);
    return new DataView(u.buffer);
  }
  function fire(target, type, handlerName) {
    var ev = new Event(type, { bubbles: true });
    target.dispatchEvent(ev);
    if (typeof target[handlerName] === 'function') { try { target[handlerName](ev); } catch (e) { setTimeout(function () { throw e; }); } }
  }

  // ---------------------------------------------------------------- Bluetooth
  var devices = {}, chars = {};

  class BTCharacteristic extends EventTarget {
    constructor(service, info) {
      super();
      this.service = service;
      this.uuid = info.uuid;
      this.properties = Object.freeze(Object.assign({
        broadcast: false, read: false, writeWithoutResponse: false, write: false, notify: false,
        indicate: false, authenticatedSignedWrites: false, reliableWrite: false, writableAuxiliaries: false
      }, info.props || {}));
      this.value = null;
      this.oncharacteristicvaluechanged = null;
    }
    _a(extra) {
      var a = { device: this.service.device.id, service: this.service.uuid, char: this.uuid };
      if (extra) for (var k in extra) a[k] = extra[k];
      return a;
    }
    startNotifications() { var self = this; return call('notify', this._a({ on: true })).then(function () { return self; }); }
    stopNotifications() { var self = this; return call('notify', this._a({ on: false })).then(function () { return self; }); }
    readValue() { var self = this; return call('read', this._a()).then(function (b) { self.value = fromB64(b); return self.value; }); }
    writeValue(v) { return this._w(v, 'auto'); }
    writeValueWithResponse(v) { return this._w(v, 'with'); }
    writeValueWithoutResponse(v) { return this._w(v, 'without'); }
    _w(v, mode) { return call('write', this._a({ data: toB64(v), mode: mode })).then(function () { return undefined; }); }
  }

  class BTService {
    constructor(device, uuid) { this.device = device; this.uuid = uuid; this.isPrimary = true; }
    getCharacteristics(uuid) {
      var self = this;
      return call('chars', { device: this.device.id, service: this.uuid }).then(function (list) {
        var out = list.map(function (info) {
          var key = self.device.id + '|' + self.uuid + '|' + info.uuid;
          if (!chars[key]) chars[key] = new BTCharacteristic(self, info);
          return chars[key];
        });
        if (uuid !== undefined) {
          var u = canon(uuid);
          out = out.filter(function (c) { return c.uuid === u; });
          if (!out.length) throw err('NotFoundError', 'No Characteristics matching UUID ' + u + ' found in Service.');
        }
        return out;
      });
    }
    getCharacteristic(uuid) { return this.getCharacteristics(uuid).then(function (l) { return l[0]; }); }
  }

  class BTServer {
    constructor(device) { this.device = device; this.connected = false; }
    connect() {
      var self = this;
      return call('connect', { device: this.device.id }).then(function () { self.connected = true; return self; });
    }
    disconnect() {
      if (!this.connected) return;
      this.connected = false;
      call('disconnect', { device: this.device.id }).catch(function () {});
    }
    getPrimaryServices(uuid) {
      var self = this;
      if (!this.connected) return Promise.reject(err('NetworkError', 'GATT Server is disconnected.'));
      return call('services', { device: this.device.id }).then(function (list) {
        var out = list.map(function (u) { return new BTService(self.device, u); });
        if (uuid !== undefined) {
          var u = canon(uuid);
          out = out.filter(function (s) { return s.uuid === u; });
          if (!out.length) throw err('NotFoundError', 'No Services matching UUID ' + u + ' found in Device.');
        }
        return out;
      });
    }
    getPrimaryService(uuid) { return this.getPrimaryServices(uuid).then(function (l) { return l[0]; }); }
  }

  class BTDevice extends EventTarget {
    constructor(id, name) { super(); this.id = id; this.name = name; this.gatt = new BTServer(this); this.ongattserverdisconnected = null; }
  }

  var bluetooth = {
    getAvailability: function () { return Promise.resolve(true); },
    requestDevice: function () {
      return call('requestDevice', {}).then(function (d) {
        var dev = devices[d.id];
        if (!dev) { dev = new BTDevice(d.id, d.name); devices[d.id] = dev; } else dev.name = d.name;
        return dev;
      });
    }
  };

  // ---------------------------------------------------------------- Поделиться / копировать
  function share(data) {
    data = data || {};
    var files = data.files ? Array.prototype.slice.call(data.files) : [];
    return Promise.all(files.map(function (f) {
      return f.arrayBuffer().then(function (b) { return { name: f.name || 'file', data: toB64(b) }; });
    })).then(function (fl) {
      var text = [data.text, data.url].filter(Boolean).join('\n');
      return call('share', { title: data.title || '', text: text, files: fl });
    }).then(function () { return undefined; });
  }
  var clipboard = {
    writeText: function (t) { return call('clip', { text: String(t) }).then(function () { return undefined; }); },
    readText: function () { return Promise.reject(err('NotAllowedError', 'Чтение буфера недоступно')); }
  };

  function define(name, desc) {
    try { Object.defineProperty(Navigator.prototype, name, desc); } catch (e) {}
    try { Object.defineProperty(navigator, name, desc); } catch (e) {}
  }
  define('bluetooth', { get: function () { return bluetooth; }, configurable: true });
  define('share', { value: share, configurable: true, writable: true });
  define('canShare', { value: function (d) { return !!d; }, configurable: true, writable: true });
  define('clipboard', { get: function () { return clipboard; }, configurable: true });

  // ---------------------------------------------------------------- ответы от айфона
  window.__knative = {
    _done: function (id, ok, v) {
      var p = pending[id];
      if (!p) return;
      delete pending[id];
      if (ok) p.res(v);
      else p.rej(err((v && v.name) || 'NetworkError', (v && v.message) || 'Ошибка Bluetooth'));
    },
    _value: function (dev, svc, chr, b64) {
      var c = chars[dev + '|' + svc + '|' + chr];
      if (!c) return;
      c.value = fromB64(b64);
      fire(c, 'characteristicvaluechanged', 'oncharacteristicvaluechanged');
    },
    _disconnected: function (dev) {
      var d = devices[dev];
      if (!d) return;
      d.gatt.connected = false;
      fire(d, 'gattserverdisconnected', 'ongattserverdisconnected');
    }
  };
  window.KDIAG_NATIVE_APP = true;
})();
