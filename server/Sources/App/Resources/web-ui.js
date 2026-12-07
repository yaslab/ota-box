"use strict";
const main=document.getElementById("main"), nav=document.getElementById("nav");
let csrfToken=null, currentUser=null;
const esc=v=>String(v??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
const val=id=>document.getElementById(id)?.value??"";
const fmtDate=v=>v?new Date(v).toLocaleString("ja-JP"):"";
const platformName=p=>({ios:"iOS",android:"Android",desktop:"Desktop"}[p]||p||"");
// The return path can carry a distribution page token (/d/{token}),
// so it is kept in sessionStorage, never in a query string: a query
// would end up in the Caddy access log (docs/design/security.md).
function safeNext(){const n=sessionStorage.getItem("ota-next");return n&&n.startsWith("/")&&!n.startsWith("//")?n:"/";}
function loginRedirect(){sessionStorage.setItem("ota-next",location.pathname+location.search);location.href="/login";}
async function api(path,options={}){
  const headers={...(options.headers||{})};
  let body=options.body;
  if(body!==undefined&&!(body instanceof FormData)&&typeof body!=="string"){headers["Content-Type"]="application/json";body=JSON.stringify(body);}
  if(options.method&&options.method!=="GET"&&csrfToken)headers["X-CSRF-Token"]=csrfToken;
  const res=await fetch(path,{...options,headers,body,credentials:"same-origin"});
  const text=await res.text();let data=null;try{data=text?JSON.parse(text):null;}catch(e){data=text;}
  if(!res.ok){const err=new Error(data?.error?.message||("エラーが発生しました（"+res.status+"）"));err.status=res.status;err.data=data;throw err;}
  return data;
}
function showError(e){const el=document.getElementById("error");if(el){el.textContent=e.message;el.hidden=false;}else{main.insertAdjacentHTML("afterbegin",'<p class="notice danger-box error">'+esc(e.message)+"</p>");}}
function errorBox(){return '<p id="error" class="notice danger-box error" hidden></p>';}
async function loadAccount(){
  try{const a=await api("/account");currentUser=a;csrfToken=a.csrf_token;
    nav.innerHTML='<a href="/">ホーム</a>'+(a.role==="admin"?'<a href="/admin">管理</a>':"")+'<a href="/account/settings">アカウント</a><button type="button" data-action="logout">ログアウト</button><span class="small">'+esc(a.name)+"</span>";
    return a;
  }catch(e){currentUser=null;csrfToken=null;nav.innerHTML='<a href="/login">ログイン</a>';return null;}
}
async function logout(){try{await api("/auth/logout",{method:"POST",body:{}});}catch(e){}location.href="/login";}
async function requireLogin(){const a=await loadAccount();if(!a){loginRedirect();throw new Error("ログインが必要です");}return a;}
async function requireAdmin(){const a=await requireLogin();if(a.role!=="admin"){main.innerHTML='<div class="narrow"><h1>管理</h1><p class="notice danger-box">管理者権限が必要です。</p></div>';throw new Error("管理者権限が必要です");}return a;}
function adminNav(active){
  const items=[["apps","アプリ・リリース"],["pages","配布ページ"],["users","ユーザー"],["tokens","APIトークン"],["devices","端末"],["audit-logs","監査ログ"],["failed-mail","送信失敗メール"],["profile-expiry","プロファイル期限"]];
  return '<div class="actions">'+items.map(([id,label])=>'<a class="button '+(id===active?"":"secondary")+'" href="/admin/'+id+'">'+label+"</a>").join("")+"</div>";
}
function recoveryCodesHTML(codes){return '<section class="card"><h2>リカバリーコード</h2><p class="notice warn-box">この画面で一度だけ表示します。安全な場所に保管してください。</p><div class="grid">'+codes.map(c=>"<code>"+esc(c)+"</code>").join("")+'</div><p><a class="button" href="/login">ログインへ</a></p></section>';}

// MARK: - Home / auth / account

async function screenHome(){
  await requireLogin();
  const data=await api("/api/home");csrfToken=data.csrf_token;currentUser=data.user;
  const cards=data.pages.map(item=>{
    const release=item.release;
    const version=release?esc(release.version)+" ("+esc(release.build_number)+")":"配布中のリリースはありません";
    return '<section class="card"><div class="row"><img class="icon small" src="'+esc(item.icon_url)+'" alt="">'+
      '<div><h2>'+esc(item.app.name)+'</h2><div class="muted">'+esc(item.page.name)+" · "+esc(platformName(item.app.platform))+" · "+version+"</div></div></div>"+
      '<p><span class="badge">'+(item.page.release_mode==="pinned"?"特定リビジョン固定":"最新固定")+"</span></p>"+
      '<a class="button" href="'+esc(item.distribution_url)+'">開く</a></section>';
  }).join("");
  main.innerHTML="<h1>配布ページ</h1>"+(cards?'<div class="grid">'+cards+"</div>":'<section class="card"><p>閲覧できる配布ページはありません。</p></section>')+
    '<section class="card"><h2>端末登録</h2><p class="muted">iOS の Ad Hoc 配布では、端末がプロファイルに含まれている必要があります。</p><a class="button secondary" href="/device-registration">端末登録の案内</a></section>';
}

function screenLogin(){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>ログイン</h1><section class="card">'+errorBox()+
    '<form data-submit="submitLogin"><label>メールアドレス<input id="email" type="email" autocomplete="username" required></label>'+
    '<label>パスワード<input id="password" type="password" autocomplete="current-password" required></label>'+
    '<p><button>次へ</button></p></form><p><a href="/password-reset">パスワードを忘れた場合</a></p></section></div>';
}
async function submitLogin(event){event.preventDefault();
  try{await api("/auth/login",{method:"POST",body:{email:val("email"),password:val("password")}});
    location.href="/totp";
  }catch(e){showError(e);}return false;}

function screenTOTP(){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>認証コード</h1><section class="card">'+errorBox()+
    '<p>認証アプリの6桁コード、またはリカバリーコードを入力してください。</p>'+
    '<form data-submit="submitTOTP"><label>コード<input id="code" inputmode="numeric" autocomplete="one-time-code" required></label>'+
    '<p><button>ログイン</button></p></form></section></div>';
}
async function submitTOTP(event){event.preventDefault();
  try{const data=await api("/auth/totp",{method:"POST",body:{code:val("code")}});csrfToken=data.csrf_token;const next=safeNext();sessionStorage.removeItem("ota-next");location.href=next;}
  catch(e){showError(e);}return false;}

function screenPasswordResetRequest(){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>パスワード再設定</h1><section class="card">'+errorBox()+
    '<p>登録メールアドレスへ再設定リンクを送ります。</p><form data-submit="submitPasswordResetRequest">'+
    '<label>メールアドレス<input id="email" type="email" autocomplete="username" required></label>'+
    '<p><button>リンクを送る</button></p></form></section></div>';
}
async function submitPasswordResetRequest(event){event.preventDefault();
  try{await api("/auth/password-reset",{method:"POST",body:{email:val("email")}});
    main.innerHTML='<div class="narrow"><h1>パスワード再設定</h1><section class="card"><p>メールを送信しました。リンクから新しいパスワードを設定してください。</p></section></div>';
  }catch(e){showError(e);}return false;}

function screenPasswordReset(token){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>パスワード再設定</h1><section class="card">'+errorBox()+
    '<form data-submit="submitPasswordReset" data-token="'+esc(token)+'">'+
    '<label>新しいパスワード<input id="password" type="password" autocomplete="new-password" required></label>'+
    '<label>TOTP コード（またはリカバリーコード）<input id="code" inputmode="numeric" autocomplete="one-time-code" required></label>'+
    '<p><button>設定する</button></p></form></section></div>';
}
async function submitPasswordReset(event,token){event.preventDefault();
  try{await api("/auth/password-reset/"+encodeURIComponent(token),{method:"POST",body:{password:val("password"),code:val("code")}});
    main.innerHTML='<div class="narrow"><h1>パスワード再設定</h1><section class="card"><p>パスワードを設定しました。</p><p><a class="button" href="/login">ログインへ</a></p></section></div>';
  }catch(e){showError(e);}return false;}

function setupStepHTML(kind,token,otpauthURL){
  const secret=new URL(otpauthURL).searchParams.get("secret")||"";
  return '<section class="card"><h2>TOTP登録</h2>'+errorBox()+
    '<p>認証アプリで QRコードを読み取るか、シークレットを入力してください。</p>'+qrHTML("setup-qr")+
    '<p>シークレット: <code>'+esc(secret)+'</code></p>'+
    '<form data-submit="submitSetupConfirm" data-kind="'+esc(kind)+'" data-token="'+esc(token)+'">'+
    '<label>確認コード<input id="code" inputmode="numeric" autocomplete="one-time-code" required></label>'+
    '<p><button>登録する</button></p></form></section>';
}
function screenActivation(token){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>アカウントの有効化</h1><section class="card"><h2>1. パスワード設定</h2>'+errorBox()+
    '<form data-submit="submitActivation" data-token="'+esc(token)+'">'+
    '<label>パスワード<input id="password" type="password" autocomplete="new-password" required></label>'+
    '<p><button>次へ</button></p></form></section><div id="setup"></div></div>';
}
async function submitActivation(event,token){event.preventDefault();
  try{const data=await api("/auth/activate/"+encodeURIComponent(token),{method:"POST",body:{password:val("password")}});
    document.getElementById("setup").innerHTML=setupStepHTML("activate",token,data.otpauth_url);
    drawQR(document.getElementById("setup-qr"),data.otpauth_url);
  }catch(e){showError(e);}return false;}

function screenTOTPReset(token){
  loadAccount();
  main.innerHTML='<div class="narrow"><h1>TOTPの再登録</h1><section class="card">'+errorBox()+
    '<form data-submit="submitTOTPReset" data-token="'+esc(token)+'">'+
    '<label>現在のパスワード<input id="password" type="password" autocomplete="current-password" required></label>'+
    '<p><button>次へ</button></p></form></section><div id="setup"></div></div>';
}
async function submitTOTPReset(event,token){event.preventDefault();
  try{const data=await api("/auth/totp-reset/"+encodeURIComponent(token),{method:"POST",body:{password:val("password")}});
    document.getElementById("setup").innerHTML=setupStepHTML("totp-reset",token,data.otpauth_url);
    drawQR(document.getElementById("setup-qr"),data.otpauth_url);
  }catch(e){showError(e);}return false;}

async function submitSetupConfirm(event,kind,token){event.preventDefault();
  try{const data=await api("/auth/"+kind+"/"+encodeURIComponent(token)+"/confirm",{method:"POST",body:{code:val("code")}});
    main.innerHTML='<div class="narrow"><h1>登録完了</h1>'+recoveryCodesHTML(data.recovery_codes)+"</div>";
  }catch(e){showError(e);}return false;}

async function screenAccount(){
  const account=await requireLogin();
  const sessions=await api("/account/sessions");
  const rows=sessions.map(s=>"<tr><td>"+esc(fmtDate(s.created_at))+"</td><td>"+esc(fmtDate(s.last_accessed_at))+"</td><td>"+esc(s.ip_address||"")+"</td><td>"+esc(s.user_agent||"")+"</td><td>"+(s.current?'<span class="badge">現在</span>':'<button class="small danger" data-action="revokeSession" data-id="'+s.id+'">ログアウト</button>')+"</td></tr>").join("");
  main.innerHTML="<h1>アカウント</h1>"+errorBox()+
    '<section class="card"><p>'+esc(account.name)+"（"+esc(account.email)+"） · "+esc(account.role)+"</p></section>"+
    '<section class="card"><h2>パスワード変更</h2><form data-submit="submitPasswordChange">'+
    '<label>現在のパスワード<input id="current-password" type="password" autocomplete="current-password" required></label>'+
    '<label>新しいパスワード<input id="new-password" type="password" autocomplete="new-password" required></label>'+
    '<label>TOTP コード<input id="password-code" inputmode="numeric" autocomplete="one-time-code" required></label>'+
    '<p><button>変更する</button></p></form></section>'+
    '<section class="card"><h2>リカバリーコード</h2><form data-submit="submitRecoveryCodes">'+
    '<label>TOTP コード<input id="recovery-code" inputmode="numeric" autocomplete="one-time-code" required></label>'+
    '<p><button>再発行する</button></p></form><div id="recovery-result"></div></section>'+
    '<section class="card"><h2>ログイン中のセッション</h2><div class="scroll"><table><tr><th>開始</th><th>最終アクセス</th><th>IP</th><th>端末・ブラウザ</th><th></th></tr>'+rows+"</table></div>"+
    '<p><button class="secondary" data-action="revokeOtherSessions">他のすべてのセッションをログアウト</button></p></section>';
}
async function submitPasswordChange(event){event.preventDefault();
  try{await api("/account/password",{method:"POST",body:{current_password:val("current-password"),new_password:val("new-password"),code:val("password-code")}});
    await loadAccount();alert("パスワードを変更しました");screenAccount();
  }catch(e){showError(e);}return false;}
async function submitRecoveryCodes(event){event.preventDefault();
  try{const data=await api("/account/recovery-codes",{method:"POST",body:{code:val("recovery-code")}});
    document.getElementById("recovery-result").innerHTML=recoveryCodesHTML(data.recovery_codes);
  }catch(e){showError(e);}return false;}
async function revokeSession(id){try{await api("/account/sessions/"+id,{method:"DELETE"});screenAccount();}catch(e){showError(e);}}
async function revokeOtherSessions(){try{await api("/account/sessions/revoke-others",{method:"POST",body:{}});screenAccount();}catch(e){showError(e);}}

async function screenDeviceRegistration(){
  await loadAccount();
  main.innerHTML='<div class="narrow"><h1>端末登録</h1><section class="card">'+
    '<p>iOS の Ad Hoc 配布では、インストールする端末の UDID がプロファイルに含まれている必要があります。</p>'+
    '<p>現在は管理者が端末を登録します。UDID と利用者名を管理者へ伝えてください。登録後に新しいビルドが配布されると、配布ページで対応状況を確認できます。</p>'+
    '<a class="button secondary" href="/">ホームへ戻る</a></section></div>';
}

// MARK: - Distribution page

function artifactButtons(app,release){
  if(!release||!release.download_available)return "";
  return release.artifacts.map(a=>{
    if(app.platform==="ios"&&a.install_url)
      return '<a class="button" href="'+esc(a.install_url)+'">インストール</a>';
    if(a.download_url)
      return '<a class="button" href="'+esc(a.download_url)+'">'+esc(a.file_name)+" をダウンロード</a>";
    return "";
  }).join(" ");
}
function compatibilityHTML(app,data){
  if(app.platform!=="ios")return "";
  const c=data.device_compatibility;
  let body="";
  if(c.status==="unlimited")body='<p class="ok"><strong>このビルドは端末を限定しません。</strong></p>';
  else if(c.status==="no_devices")body='<p class="warn"><strong>登録済みの端末がありません。</strong></p><p><a href="/device-registration">端末登録の案内</a></p>';
  else if(c.status==="included"||c.status==="not_included"){
    body="<div class=\"scroll\"><table><tr><th>端末</th><th>OS</th><th>対応状況</th></tr>"+
      c.devices.map(d=>"<tr><td>"+esc(d.product||"端末")+"</td><td>"+esc(d.os_version||"")+"</td><td>"+(d.included?'<span class="ok">この端末にインストールできます</span>':'<span class="warn">このビルドには含まれていません。管理者に再ビルドを依頼してください</span>')+"</td></tr>").join("")+"</table></div>";
  }
  return body?'<section class="card"><h2>端末の対応状況</h2>'+body+"</section>":"";
}
function platformGuidance(app){
  const ua=navigator.userAgent;
  const isIOS=/iPhone|iPad|iPod/.test(ua), isAndroid=/Android/.test(ua);
  let messages=[];
  if(app.platform==="ios"){
    messages.push("iOS では Safari で開いてください。");
    messages.push("インストールできない場合は端末登録が必要です。");
    if(!isIOS)messages.push("このビルドは iOS 用です。iPhone / iPad で開いてください。");
  }else if(app.platform==="android"){
    if(!isAndroid)messages.push("このビルドは Android 用です。Android 端末で開いてください。");
  }else if(app.platform==="desktop"){
    messages.push("お使いの OS 向けのファイルをダウンロードしてください。");
  }
  return '<p class="notice">'+messages.map(esc).join("<br>")+'<br><a href="/device-registration">端末登録の案内</a></p>';
}
async function screenDistribution(apiPath){
  await loadAccount();
  let data;
  try{data=await api(apiPath);}
  catch(e){
    if(e.status===401){loginRedirect();return;}
    main.innerHTML='<div class="narrow"><h1>配布ページ</h1><p class="notice danger-box">'+esc(e.message)+'</p><p><a class="button secondary" href="/">ホームへ戻る</a></p></div>';
    return;
  }
  const app=data.app,release=data.release;
  const version=release?esc(release.version)+"（"+esc(release.build_number)+"） · "+esc(fmtDate(release.created_at))+" 更新":"配布中のリリースはありません";
  const history=data.history.map(r=>"<tr><td>"+esc(r.version)+" ("+esc(r.build_number)+")</td><td>"+esc(fmtDate(r.created_at))+"</td><td>"+
    (release&&r.id===release.id?'<span class="badge">表示中</span>':artifactButtons(app,r))+"</td></tr>").join("");
  main.innerHTML='<section class="card"><div class="row"><img class="icon" src="'+esc(data.icon_url)+'" alt="">'+
    "<div><h1>"+esc(app.name)+'</h1><div class="muted">'+esc(data.page.name)+" · "+esc(platformName(app.platform))+" · "+version+"</div></div></div>"+
    (release?.release_notes?'<p class="pre-wrap">'+esc(release.release_notes)+"</p>":"")+
    (release&&!release.download_available?'<p class="notice warn-box">このリリースは現在配布されていません。</p>':"")+
    '<p class="actions">'+artifactButtons(app,release)+"</p>"+platformGuidance(app)+"</section>"+
    compatibilityHTML(app,data)+
    '<section class="card"><h2>QRコード</h2>'+qrHTML("page-qr")+'<p class="muted">スマートフォンで読み取って開けます。</p></section>'+
    '<section class="card"><h2>バージョン履歴</h2><div class="scroll"><table><tr><th>バージョン</th><th>更新日時</th><th></th></tr>'+history+"</table></div></section>";
  drawQR(document.getElementById("page-qr"),location.href);
}


// MARK: - Admin screens

function screenAdminHome(){
  main.innerHTML="<h1>管理</h1>"+adminNav("")+
    '<section class="card"><p>アプリ、配布ページ、ユーザー、端末などを管理します。</p></section>';
}

let adminApps=[], adminSelectedAppID=null, uploadFiles=[];
async function screenAdminApps(){
  await requireAdmin();
  adminApps=await api("/api/apps");
  if(!adminSelectedAppID&&adminApps.length)adminSelectedAppID=adminApps[0].id;
  const app=adminApps.find(a=>a.id===adminSelectedAppID);
  let releases=[];
  if(app)releases=await api("/api/apps/"+app.id+"/releases");
  const appOptions=adminApps.map(a=>'<option value="'+a.id+'"'+(a.id===adminSelectedAppID?" selected":"")+">"+esc(a.name)+"（"+esc(platformName(a.platform))+"）</option>").join("");
  const releaseRows=releases.map(r=>"<tr><td>"+esc(r.version)+" ("+esc(r.build_number)+")</td><td>"+esc(r.status)+"</td><td>"+esc(fmtDate(r.created_at))+"</td>"+
    '<td><textarea id="notes-'+r.id+'" rows="2">'+esc(r.release_notes||"")+"</textarea></td>"+
    '<td><label class="small"><input type="checkbox" id="protected-'+r.id+'"'+(r.is_protected?" checked":"")+"> 保護</label>"+
    '<div class="actions"><button class="small" data-action="saveRelease" data-id="'+r.id+'">保存</button>'+
    (r.status==="active"?'<button class="small secondary" data-action="setReleaseStatus" data-id="'+r.id+'" data-arg="disabled">無効化</button>':"")+
    (r.status==="disabled"?'<button class="small secondary" data-action="setReleaseStatus" data-id="'+r.id+'" data-arg="active">有効化</button>':"")+
    "</div></td></tr>").join("");
  main.innerHTML="<h1>アプリ・リリース</h1>"+adminNav("apps")+errorBox()+
    '<section class="card"><h2>アプリ登録</h2><form data-submit="createApp"><div class="grid">'+
    '<label>名前<input id="app-name" required></label>'+
    '<label>プラットフォーム<select id="app-platform"><option value="ios">iOS</option><option value="android">Android</option><option value="desktop">Desktop</option></select></label>'+
    '<label>bundle_id / パッケージ名<input id="app-bundle"></label></div><p><button>登録する</button></p></form></section>'+
    '<section class="card"><h2>アップロード</h2>'+
    (adminApps.length?'<label>アプリ<select id="upload-app" data-change="selectAdminApp">'+appOptions+"</select></label>":"<p>アプリがありません。</p>")+
    (app?'<div class="drop" id="drop-zone">ここにファイルをドラッグ＆ドロップ<br><input id="upload-files" type="file" multiple data-change="setUploadFiles"></div>'+
      '<div id="upload-file-list"></div>'+
      (app.platform==="desktop"?'<div class="grid"><label>バージョン<input id="upload-version" required></label><label>ビルド番号<input id="upload-build" required></label></div>':"")+
      '<label>リリースノート<textarea id="upload-notes"></textarea></label>'+
      '<p><button data-action="submitUpload">アップロード</button></p>':"")+
    "</section>"+
    '<section class="card"><h2>リリース</h2><div class="scroll"><table><tr><th>バージョン</th><th>状態</th><th>作成日時</th><th>リリースノート</th><th></th></tr>'+releaseRows+"</table></div></section>";
  const drop=document.getElementById("drop-zone");
  if(drop){
    drop.addEventListener("dragover",e=>{e.preventDefault();drop.classList.add("over");});
    drop.addEventListener("dragleave",()=>drop.classList.remove("over"));
    drop.addEventListener("drop",e=>{e.preventDefault();drop.classList.remove("over");setUploadFiles(e.dataTransfer.files);});
  }
  renderUploadFiles();
}
async function createApp(event){event.preventDefault();
  try{const app=await api("/api/apps",{method:"POST",body:{name:val("app-name"),platform:val("app-platform"),bundle_id:val("app-bundle")||null}});
    adminSelectedAppID=app.id;screenAdminApps();
  }catch(e){showError(e);}return false;}
function selectAdminApp(id){adminSelectedAppID=Number(id);uploadFiles=[];screenAdminApps();}
function setUploadFiles(files){uploadFiles=[...files];renderUploadFiles();}
function partNameOptions(app){
  if(app.platform==="ios")return [["file","file（IPA）"]];
  if(app.platform==="android")return [["file","file（universal APK）"],["file_arm64-v8a","file_arm64-v8a"],["file_armeabi-v7a","file_armeabi-v7a"],["file_x86_64","file_x86_64"],["file_x86","file_x86"]];
  return [["file_macos","file_macos"],["file_windows","file_windows"],["file_linux","file_linux"]];
}
function renderUploadFiles(){
  const el=document.getElementById("upload-file-list");if(!el)return;
  const app=adminApps.find(a=>a.id===adminSelectedAppID);if(!app)return;
  const options=partNameOptions(app);
  el.innerHTML=uploadFiles.map((f,i)=>'<div class="row"><span>'+esc(f.name)+'</span><select id="part-'+i+'">'+
    options.map(([v,label])=>'<option value="'+v+'">'+label+"</option>").join("")+"</select></div>").join("");
}
async function submitUpload(){
  try{
    if(!uploadFiles.length)throw new Error("ファイルを選んでください");
    const form=new FormData();
    uploadFiles.forEach((f,i)=>form.append(val("part-"+i)||"file",f,f.name));
    if(document.getElementById("upload-version"))form.append("version",val("upload-version"));
    if(document.getElementById("upload-build"))form.append("build_number",val("upload-build"));
    if(val("upload-notes"))form.append("release_notes",val("upload-notes"));
    await api("/api/apps/"+adminSelectedAppID+"/releases",{method:"POST",body:form});
    uploadFiles=[];screenAdminApps();
  }catch(e){showError(e);}
}
async function saveRelease(id){
  try{await api("/api/releases/"+id,{method:"PATCH",body:{release_notes:val("notes-"+id)||null,is_protected:document.getElementById("protected-"+id).checked}});
    screenAdminApps();
  }catch(e){showError(e);}
}
async function setReleaseStatus(id,status){
  try{await api("/api/releases/"+id,{method:"PATCH",body:{status}});screenAdminApps();}
  catch(e){showError(e);}
}

let adminPages=[], adminUsers=[], adminPageApps=[];
async function screenAdminPages(){
  await requireAdmin();
  [adminPageApps,adminUsers,adminPages]=await Promise.all([api("/api/apps"),api("/api/users"),api("/api/pages")]);
  const appName=id=>adminPageApps.find(a=>a.id===id)?.name||id;
  const userOptions=selected=>adminUsers.map(u=>'<option value="'+u.id+'"'+(selected.includes(u.id)?" selected":"")+">"+esc(u.name)+"（"+esc(u.email)+"）</option>").join("");
  const rows=adminPages.map(page=>'<tr><td><input id="page-name-'+page.id+'" value="'+esc(page.name)+'"></td><td>'+esc(appName(page.app_id))+"</td><td>"+esc(page.status)+"</td>"+
    '<td><select id="page-mode-'+page.id+'"><option value="latest"'+(page.release_mode==="latest"?" selected":"")+'>最新固定</option><option value="pinned"'+(page.release_mode==="pinned"?" selected":"")+'>特定リビジョン固定</option></select>'+
    '<select id="page-pinned-'+page.id+'"></select></td>'+
    '<td><input id="page-expires-'+page.id+'" type="datetime-local" value="'+localInputValue(page.expires_at)+'"></td>'+
    '<td><label class="small">閲覧ユーザー<select id="page-users-'+page.id+'" multiple size="4">'+userOptions(page.user_ids)+"</select></label>"+
    '<div class="actions"><button class="small" data-action="savePage" data-id="'+page.id+'">保存</button>'+
    (page.status==="active"?'<button class="small secondary" data-action="rotatePageToken" data-id="'+page.id+'">トークン再発行</button><button class="small danger" data-action="revokePage" data-id="'+page.id+'">失効</button>':"")+
    "</div></td></tr>").join("");
  main.innerHTML="<h1>配布ページ</h1>"+adminNav("pages")+errorBox()+'<div id="issued-page"></div>'+
    '<section class="card"><h2>新規作成</h2><form data-submit="createPage"><div class="grid">'+
    '<label>アプリ<select id="page-app" data-change="loadPinnedReleases">'+adminPageApps.map(a=>'<option value="'+a.id+'">'+esc(a.name)+"</option>").join("")+"</select></label>"+
    '<label>名前<input id="page-name" required placeholder="社内用"></label>'+
    '<label>対象<select id="page-mode" data-change="togglePinned"><option value="latest">最新固定</option><option value="pinned">特定リビジョン固定</option></select></label>'+
    '<label id="pinned-field" hidden>対象リリース<select id="page-pinned"></select></label>'+
    '<label>有効期限<input id="page-expires" type="datetime-local"></label></div>'+
    '<label>閲覧を許可するユーザー<select id="page-users" multiple size="5">'+userOptions([])+"</select></label>"+
    '<p><button>作成する</button></p><p class="notice">ページ URL は作成時とトークン再発行時にだけ表示します。</p></form></section>'+
    '<section class="card"><div class="scroll"><table><tr><th>名前</th><th>アプリ</th><th>状態</th><th>対象</th><th>期限</th><th>閲覧ユーザー・操作</th></tr>'+rows+"</table></div></section>";
  loadPinnedReleases();
  for(const page of adminPages)loadPagePinnedReleases(page);
}
function localInputValue(iso){
  if(!iso)return "";
  const d=new Date(iso);if(isNaN(d))return "";
  const pad=n=>String(n).padStart(2,"0");
  return d.getFullYear()+"-"+pad(d.getMonth()+1)+"-"+pad(d.getDate())+"T"+pad(d.getHours())+":"+pad(d.getMinutes());
}
async function loadPagePinnedReleases(page){
  const select=document.getElementById("page-pinned-"+page.id);if(!select)return;
  try{const releases=await api("/api/apps/"+page.app_id+"/releases");
    select.innerHTML=releases.map(r=>'<option value="'+r.id+'">'+esc(r.version)+" ("+esc(r.build_number)+")"+(r.status!=="active"?" ["+esc(r.status)+"]":"")+"</option>").join("");
    if(page.pinned_release_id)select.value=String(page.pinned_release_id);
  }catch(e){showError(e);}
}
function selectedIDs(id){return [...document.getElementById(id).selectedOptions].map(o=>Number(o.value));}
function togglePinned(){document.getElementById("pinned-field").hidden=val("page-mode")!=="pinned";}
async function loadPinnedReleases(){
  const appID=val("page-app");if(!appID)return;
  try{const releases=await api("/api/apps/"+appID+"/releases");
    document.getElementById("page-pinned").innerHTML=releases.filter(r=>r.status==="active")
      .map(r=>'<option value="'+r.id+'">'+esc(r.version)+" ("+esc(r.build_number)+")</option>").join("");
  }catch(e){showError(e);}
}
function showIssuedPage(page){
  document.getElementById("issued-page").innerHTML='<section class="card"><h2>配布ページ URL</h2><p class="notice warn-box">この URL は今だけ表示します。</p><p><code>'+esc(page.page_url)+"</code></p>"+qrHTML("issued-qr")+"</section>";
  drawQR(document.getElementById("issued-qr"),page.page_url);
}
async function createPage(event){event.preventDefault();
  try{const mode=val("page-mode");
    const body={app_id:Number(val("page-app")),name:val("page-name"),release_mode:mode,user_ids:selectedIDs("page-users")};
    if(mode==="pinned")body.pinned_release_id=Number(val("page-pinned"));
    if(val("page-expires"))body.expires_at=new Date(val("page-expires")).toISOString();
    const page=await api("/api/pages",{method:"POST",body});
    await screenAdminPages();showIssuedPage(page);
  }catch(e){showError(e);}return false;}
async function savePage(id){
  try{const mode=val("page-mode-"+id);
    const body={name:val("page-name-"+id),release_mode:mode,
      pinned_release_id:mode==="pinned"?Number(val("page-pinned-"+id)):null,
      expires_at:val("page-expires-"+id)?new Date(val("page-expires-"+id)).toISOString():null,
      user_ids:selectedIDs("page-users-"+id)};
    await api("/api/pages/"+id,{method:"PATCH",body});screenAdminPages();}
  catch(e){showError(e);}
}
async function rotatePageToken(id){
  if(!confirm("旧 URL は使えなくなります。トークンを再発行しますか？"))return;
  try{const page=await api("/api/pages/"+id+"/rotate-token",{method:"POST",body:{}});
    await screenAdminPages();showIssuedPage(page);
  }catch(e){showError(e);}
}
async function revokePage(id){
  if(!confirm("この配布ページを失効しますか？"))return;
  try{await api("/api/pages/"+id+"/revoke",{method:"POST",body:{}});screenAdminPages();}
  catch(e){showError(e);}
}

async function screenAdminUsers(){
  await requireAdmin();
  const users=await api("/api/users");
  const rows=users.map(u=>"<tr><td>"+u.id+"</td>"+
    '<td><input id="user-name-'+u.id+'" value="'+esc(u.name)+'"></td>'+
    '<td><input id="user-email-'+u.id+'" value="'+esc(u.email)+'"></td>'+
    '<td><select id="user-role-'+u.id+'"><option value="tester"'+(u.role==="tester"?" selected":"")+'>tester</option><option value="admin"'+(u.role==="admin"?" selected":"")+">admin</option></select></td>"+
    '<td><select id="user-status-'+u.id+'"><option value="active"'+(u.status==="active"?" selected":"")+'>active</option><option value="disabled"'+(u.status==="disabled"?" selected":"")+">disabled</option></select><div class=\"small muted\">"+esc(u.status)+"</div></td>"+
    '<td><div class="actions"><button class="small" data-action="saveUser" data-id="'+u.id+'">保存</button>'+
    '<button class="small secondary" data-action="resendInvitation" data-id="'+u.id+'">招待再送</button>'+
    '<button class="small secondary" data-action="resetUserTOTP" data-id="'+u.id+'">TOTPリセット</button></div></td></tr>').join("");
  main.innerHTML="<h1>ユーザー</h1>"+adminNav("users")+errorBox()+
    '<section class="card"><h2>ユーザー追加</h2><form data-submit="createUser"><div class="grid">'+
    '<label>名前<input id="new-user-name" required></label><label>メールアドレス<input id="new-user-email" type="email" required></label>'+
    '<label>ロール<select id="new-user-role"><option value="tester">tester</option><option value="admin">admin</option></select></label></div>'+
    '<p><button>招待する</button></p></form></section>'+
    '<section class="card"><div class="scroll"><table><tr><th>ID</th><th>名前</th><th>メール</th><th>ロール</th><th>状態</th><th></th></tr>'+rows+"</table></div></section>";
}
async function createUser(event){event.preventDefault();
  try{await api("/api/users",{method:"POST",body:{name:val("new-user-name"),email:val("new-user-email"),role:val("new-user-role")}});
    screenAdminUsers();
  }catch(e){showError(e);}return false;}
async function saveUser(id){
  try{await api("/api/users/"+id,{method:"PATCH",body:{name:val("user-name-"+id),email:val("user-email-"+id),role:val("user-role-"+id),status:val("user-status-"+id)}});
    screenAdminUsers();
  }catch(e){showError(e);}
}
async function resendInvitation(id){try{await api("/api/users/"+id+"/resend-invitation",{method:"POST",body:{}});alert("招待メールを再送しました");}catch(e){showError(e);}}
async function resetUserTOTP(id){if(!confirm("TOTPをリセットしますか？"))return;
  try{await api("/api/users/"+id+"/reset-totp",{method:"POST",body:{}});alert("TOTP再登録リンクを送りました");}catch(e){showError(e);}}

async function screenAdminTokens(){
  await requireAdmin();
  const [apps,tokens]=await Promise.all([api("/api/apps"),api("/api/tokens")]);
  const appName=id=>apps.find(a=>a.id===id)?.name||id;
  const now=Date.now();
  const rows=tokens.map(t=>{
    const expires=t.expires_at?new Date(t.expires_at).getTime():null;
    const warning=!t.revoked_at&&expires!==null&&expires-now<30*24*3600*1000;
    return "<tr><td>"+esc(t.name)+"</td><td>"+esc(t.kind)+"</td><td>"+esc(appName(t.app_id))+"</td><td>"+esc(fmtDate(t.expires_at))+(warning?' <span class="warn"><strong>期限が近づいています</strong></span>':"")+"</td><td>"+esc(fmtDate(t.last_used_at))+"</td><td>"+(t.revoked_at?"失効済み":"有効")+"</td>"+
      '<td>'+(t.revoked_at?"":'<button class="small danger" data-action="revokeToken" data-id="'+t.id+'">失効</button>')+"</td></tr>";
  }).join("");
  main.innerHTML="<h1>APIトークン</h1>"+adminNav("tokens")+errorBox()+'<div id="issued-token"></div>'+
    '<section class="card"><h2>発行</h2><form data-submit="createToken"><div class="grid">'+
    '<label>名前<input id="token-name" required></label>'+
    '<label>種別<select id="token-kind"><option value="upload">アップロード</option><option value="version_check">バージョンチェック</option></select></label>'+
    '<label>アプリ<select id="token-app">'+apps.map(a=>'<option value="'+a.id+'">'+esc(a.name)+"</option>").join("")+"</select></label>"+
    '<label>有効期限<input id="token-expires" type="datetime-local"></label></div>'+
    '<p><button>発行する</button></p><p class="notice">トークンの値は発行時に一度だけ表示します。アップロード用は有効期限が必須です。</p></form></section>'+
    '<section class="card"><div class="scroll"><table><tr><th>名前</th><th>種別</th><th>アプリ</th><th>期限</th><th>最終使用</th><th>状態</th><th></th></tr>'+rows+"</table></div></section>";
}
async function createToken(event){event.preventDefault();
  try{const body={name:val("token-name"),kind:val("token-kind"),app_id:Number(val("token-app"))};
    if(val("token-expires"))body.expires_at=new Date(val("token-expires")).toISOString();
    const created=await api("/api/tokens",{method:"POST",body});
    await screenAdminTokens();
    document.getElementById("issued-token").innerHTML='<section class="card"><h2>発行したトークン</h2><p class="notice warn-box">この値は今だけ表示します。</p><p><code>'+esc(created.token)+"</code></p></section>";
  }catch(e){showError(e);}return false;}
async function revokeToken(id){if(!confirm("このトークンを失効しますか？"))return;
  try{await api("/api/tokens/"+id,{method:"DELETE"});screenAdminTokens();}catch(e){showError(e);}}

async function screenAdminDevices(){
  await requireAdmin();
  const [users,devices]=await Promise.all([api("/api/users"),api("/api/devices")]);
  const userName=id=>users.find(u=>u.id===id)?.name||(id??"");
  const rows=devices.map(d=>"<tr><td><code>"+esc(d.udid)+"</code></td><td>"+esc(userName(d.user_id))+"</td><td>"+esc(d.product||"")+"</td><td>"+esc(d.os_version||"")+"</td><td>"+esc(d.status)+"</td>"+
    '<td><select id="apple-status-'+d.id+'"><option value="unregistered"'+(d.apple_registration_status==="unregistered"?" selected":"")+'>未登録</option><option value="registered"'+(d.apple_registration_status==="registered"?" selected":"")+">登録済み</option></select></td>"+
    '<td><div class="actions"><button class="small" data-action="saveDevice" data-id="'+d.id+'">保存</button>'+
    (d.status==="pending"?'<button class="small" data-action="deviceAction" data-id="'+d.id+'" data-arg="approve">承認</button><button class="small danger" data-action="deviceAction" data-id="'+d.id+'" data-arg="reject">却下</button>':"")+
    "</div></td></tr>").join("");
  main.innerHTML="<h1>端末</h1>"+adminNav("devices")+errorBox()+'<div id="csv-result"></div>'+
    '<section class="card"><h2>手入力登録</h2><form data-submit="createDevice"><div class="grid">'+
    '<label>所有者<select id="device-user">'+users.map(u=>'<option value="'+u.id+'">'+esc(u.name)+"（"+esc(u.email)+"）</option>").join("")+"</select></label>"+
    '<label>UDID<input id="device-udid" required></label><label>製品名<input id="device-product"></label><label>OSバージョン<input id="device-os"></label></div>'+
    '<p><button>登録する</button></p></form></section>'+
    '<section class="card"><h2>CSV取り込み</h2><p class="muted">列: <code>udid,user_id,product,os_version</code></p>'+
    '<label>CSV<textarea id="device-csv"></textarea></label><p><button data-action="importDevices">取り込む</button> '+
    '<a class="button secondary" href="/api/devices/export.txt">Apple一括登録用エクスポート</a></p></section>'+
    '<section class="card"><div class="scroll"><table><tr><th>UDID</th><th>所有者</th><th>製品</th><th>OS</th><th>状態</th><th>Apple登録</th><th></th></tr>'+rows+"</table></div></section>";
}
async function createDevice(event){event.preventDefault();
  try{await api("/api/devices",{method:"POST",body:{user_id:Number(val("device-user")),udid:val("device-udid"),product:val("device-product")||null,os_version:val("device-os")||null}});
    screenAdminDevices();
  }catch(e){showError(e);}return false;}
async function importDevices(){
  try{const data=await api("/api/devices",{method:"POST",headers:{"Content-Type":"text/csv"},body:val("device-csv")});
    await screenAdminDevices();
    document.getElementById("csv-result").innerHTML='<section class="card"><h2>取り込み結果</h2><div class="scroll"><table><tr><th>行</th><th>UDID</th><th>結果</th><th>メッセージ</th></tr>'+
      data.results.map(r=>"<tr><td>"+r.line+"</td><td><code>"+esc(r.udid)+"</code></td><td>"+esc(r.outcome)+"</td><td>"+esc(r.message||"")+"</td></tr>").join("")+"</table></div></section>";
  }catch(e){showError(e);}
}
async function saveDevice(id){
  try{await api("/api/devices/"+id,{method:"PATCH",body:{apple_registration_status:val("apple-status-"+id)}});screenAdminDevices();}
  catch(e){showError(e);}
}
async function deviceAction(id,action){
  try{await api("/api/devices/"+id,{method:"PATCH",body:{action}});screenAdminDevices();}
  catch(e){showError(e);}
}

let auditOffset=0;
async function screenAdminAuditLogs(){
  await requireAdmin();
  const params=new URLSearchParams(location.search);
  auditOffset=Number(params.get("offset")||0);
  const data=await api("/api/audit-logs?"+params.toString());
  const rows=data.items.map(item=>"<tr><td>"+esc(fmtDate(item.created_at))+"</td><td>"+esc(item.action)+"</td><td>"+esc(item.actor_type)+(item.actor_id?" #"+item.actor_id:"")+"</td><td>"+esc(item.target_type||"")+(item.target_id?" #"+item.target_id:"")+"</td><td>"+esc(item.ip_address||"")+"</td><td><code>"+esc(item.details||"")+"</code></td></tr>").join("");
  main.innerHTML="<h1>監査ログ</h1>"+adminNav("audit-logs")+errorBox()+
    '<section class="card"><form data-submit="filterAuditLogs"><div class="grid">'+
    '<label>操作種別<input id="audit-action" value="'+esc(params.get("action")||"")+'" placeholder="distribution_page.created"></label>'+
    '<label>操作者種別<select id="audit-actor-type"><option value="">すべて</option>'+["user","api_token","system","admin_command"].map(v=>'<option value="'+v+'"'+(params.get("actor_type")===v?" selected":"")+">"+v+"</option>").join("")+"</select></label>"+
    '<label>開始<input id="audit-from" type="datetime-local"></label><label>終了<input id="audit-to" type="datetime-local"></label></div>'+
    '<p><button>絞り込む</button></p></form></section>'+
    '<section class="card"><div class="scroll"><table><tr><th>日時</th><th>操作</th><th>操作者</th><th>対象</th><th>IP</th><th>詳細</th></tr>'+rows+"</table></div>"+
    '<div class="actions">'+(auditOffset>0?'<button class="secondary" data-action="auditPage" data-arg="-100">前へ</button>':"")+
    (data.items.length>=data.limit?'<button class="secondary" data-action="auditPage" data-arg="100">次へ</button>':"")+"</div></section>";
}
function filterAuditLogs(event){event.preventDefault();
  const params=new URLSearchParams();
  if(val("audit-action"))params.set("action",val("audit-action"));
  if(val("audit-actor-type"))params.set("actor_type",val("audit-actor-type"));
  if(val("audit-from"))params.set("from",new Date(val("audit-from")).toISOString());
  if(val("audit-to"))params.set("to",new Date(val("audit-to")).toISOString());
  location.href="/admin/audit-logs?"+params.toString();return false;}
function auditPage(delta){
  const params=new URLSearchParams(location.search);
  params.set("offset",String(Math.max(0,auditOffset+delta)));
  location.href="/admin/audit-logs?"+params.toString();
}

async function screenAdminFailedMail(){
  await requireAdmin();
  const items=await api("/api/failed-mail");
  const rows=items.map(item=>"<tr><td>"+esc(fmtDate(item.created_at))+"</td><td>"+esc(item.recipient)+"</td><td>"+esc(item.subject)+"</td><td>"+esc(item.kind)+"</td><td>"+item.attempts+"</td><td>"+esc(item.last_error||"")+"</td></tr>").join("");
  main.innerHTML="<h1>送信に失敗したメール</h1>"+adminNav("failed-mail")+
    '<section class="card"><div class="scroll"><table><tr><th>日時</th><th>宛先</th><th>件名</th><th>種別</th><th>試行</th><th>エラー</th></tr>'+rows+"</table></div>"+
    '<p class="muted">本文は表示しません（送信完了・最終失敗時に消去されます）。</p></section>';
}

async function screenAdminProfileExpiry(){
  await requireAdmin();
  const items=await api("/api/profile-expiry");
  const rows=items.map(item=>"<tr><td>"+esc(item.app_name)+"</td><td>"+esc(item.version)+" ("+esc(item.build_number)+")</td><td>"+(item.kind==="profile"?"プロファイル":"署名証明書")+'</td><td class="warn">'+esc(fmtDate(item.expires_at))+"</td></tr>").join("");
  main.innerHTML="<h1>プロファイル・証明書の期限</h1>"+adminNav("profile-expiry")+
    '<section class="card"><p class="muted">配布中の iOS リリースで、期限が30日以内に切れるものを表示します。</p>'+
    '<div class="scroll"><table><tr><th>アプリ</th><th>バージョン</th><th>種別</th><th>期限</th></tr>'+rows+"</table></div></section>";
}


// Event delegation for the data-action / data-submit / data-change
// attributes in the generated HTML. Inline handlers are not used, so
// the CSP needs no 'unsafe-inline' (docs/design/security.md).
const clickActions={
  logout:()=>logout(),
  revokeSession:el=>revokeSession(Number(el.dataset.id)),
  revokeOtherSessions:()=>revokeOtherSessions(),
  saveRelease:el=>saveRelease(Number(el.dataset.id)),
  setReleaseStatus:el=>setReleaseStatus(Number(el.dataset.id),el.dataset.arg),
  submitUpload:()=>submitUpload(),
  savePage:el=>savePage(Number(el.dataset.id)),
  rotatePageToken:el=>rotatePageToken(Number(el.dataset.id)),
  revokePage:el=>revokePage(Number(el.dataset.id)),
  saveUser:el=>saveUser(Number(el.dataset.id)),
  resendInvitation:el=>resendInvitation(Number(el.dataset.id)),
  resetUserTOTP:el=>resetUserTOTP(Number(el.dataset.id)),
  revokeToken:el=>revokeToken(Number(el.dataset.id)),
  saveDevice:el=>saveDevice(Number(el.dataset.id)),
  deviceAction:el=>deviceAction(Number(el.dataset.id),el.dataset.arg),
  importDevices:()=>importDevices(),
  auditPage:el=>auditPage(Number(el.dataset.arg)),
};
document.addEventListener("click",event=>{
  const el=event.target.closest("[data-action]");
  if(el&&clickActions[el.dataset.action])clickActions[el.dataset.action](el);
});
const submitActions={
  submitLogin,submitTOTP,submitPasswordResetRequest,submitPasswordChange,
  submitRecoveryCodes,createApp,createPage,createUser,createToken,
  createDevice,filterAuditLogs,
  submitPasswordReset:(event,form)=>submitPasswordReset(event,form.dataset.token),
  submitActivation:(event,form)=>submitActivation(event,form.dataset.token),
  submitTOTPReset:(event,form)=>submitTOTPReset(event,form.dataset.token),
  submitSetupConfirm:(event,form)=>submitSetupConfirm(event,form.dataset.kind,form.dataset.token),
};
document.addEventListener("submit",event=>{
  const form=event.target.closest("[data-submit]");
  if(form&&submitActions[form.dataset.submit])submitActions[form.dataset.submit](event,form);
});
const changeActions={
  selectAdminApp:el=>selectAdminApp(el.value),
  setUploadFiles:el=>setUploadFiles(el.files),
  loadPinnedReleases:()=>loadPinnedReleases(),
  togglePinned:()=>togglePinned(),
};
document.addEventListener("change",event=>{
  const el=event.target.closest("[data-change]");
  if(el&&changeActions[el.dataset.change])changeActions[el.dataset.change](el);
});

// MARK: - Router

(async()=>{
  const path=location.pathname;
  try{
    if(path==="/")await screenHome();
    else if(path==="/login")screenLogin();
    else if(path==="/totp")screenTOTP();
    else if(path==="/password-reset")screenPasswordResetRequest();
    else if(path.startsWith("/password-reset/"))screenPasswordReset(decodeURIComponent(path.slice("/password-reset/".length)));
    else if(path.startsWith("/activate/"))screenActivation(decodeURIComponent(path.slice("/activate/".length)));
    else if(path.startsWith("/totp-reset/"))screenTOTPReset(decodeURIComponent(path.slice("/totp-reset/".length)));
    else if(path==="/account/settings")await screenAccount();
    else if(path==="/device-registration")await screenDeviceRegistration();
    else if(path.startsWith("/d/"))await screenDistribution("/api/distribution-pages/"+encodeURIComponent(decodeURIComponent(path.slice(3))));
    else if(path.startsWith("/distribution/"))await screenDistribution("/api/distribution/"+encodeURIComponent(path.slice("/distribution/".length)));
    else if(path==="/admin"){await requireAdmin();screenAdminHome();}
    else if(path==="/admin/apps")await screenAdminApps();
    else if(path==="/admin/pages")await screenAdminPages();
    else if(path==="/admin/users")await screenAdminUsers();
    else if(path==="/admin/tokens")await screenAdminTokens();
    else if(path==="/admin/devices")await screenAdminDevices();
    else if(path==="/admin/audit-logs")await screenAdminAuditLogs();
    else if(path==="/admin/failed-mail")await screenAdminFailedMail();
    else if(path==="/admin/profile-expiry")await screenAdminProfileExpiry();
    else main.innerHTML='<div class="narrow"><h1>見つかりません</h1><p><a href="/">ホームへ戻る</a></p></div>';
  }catch(e){
    if(!main.querySelector("#error"))main.innerHTML='<div class="narrow"><h1>エラー</h1><p class="notice danger-box">'+esc(e.message)+"</p></div>";
  }
})();
