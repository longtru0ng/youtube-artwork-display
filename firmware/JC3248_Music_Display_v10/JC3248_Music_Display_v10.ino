/*
 * ESP32-S3 AMS + BLE artwork + JC3248W535C 320x480 QSPI display.
 * Arduino ESP32, NimBLE-Arduino 2.3.x (h2zero).
 *
 * Phone -> ESP32: Apple Media Service (AMS) song metadata.
 * ESP32 -> companion app: custom title/artist notifications.
 * Companion app -> ESP32: JPEG fragments on custom GATT characteristic.
 */
#include <Arduino.h>
#include <NimBLEDevice.h>
#include <Arduino_GFX_Library.h>
#include "default_art.h"
#include <JPEGDEC.h>
#include <Wire.h>
#include <FS.h>
#include <SD_MMC.h>
#include <Preferences.h>
#include <math.h>
#include <freertos/queue.h>
// Slow decorative rotation: change this value to adjust the record speed.
static float VINYL_RPM=12.0f;
static constexpr float MARQUEE_PX_PER_SEC=24.0f;
#include "glyphs.h"
#include "vinyl_assets.h"

// Apple's AMS UUIDs
static const char* AMS_SERVICE = "89D3502B-0F36-433A-8EF4-C502AD55F8DC";
static const char* AMS_UPDATE  = "2F7CABCE-808D-411F-9A0C-BB92BA96C102";

// Our own BLE GATT service, shared with ContentView.swift.
static const char* BRIDGE_SERVICE = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001000";
static const char* TITLE_UUID     = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001001";
static const char* ARTIST_UUID    = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001002";
static const char* ARTWORK_UUID   = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001003";
static const char* CACHE_UUID     = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001004";
static const char* ACK_UUID       = "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001005";

// Guition JC3248W535C_I_Y; on-board QSPI display and active-high backlight.
#define LCD_BL 1
#define PANEL_TYPE 1  // If this revision stays blank, try 2 and re-upload.
#define SCREEN_ROTATION 0  // 0 or 2 for portrait, not landscape.
#if PANEL_TYPE == 1
#define PANEL_INIT axs15231b_320480_type1_init_operations
#else
#define PANEL_INIT axs15231b_320480_type2_init_operations
#endif
Arduino_DataBus *bus = new Arduino_ESP32QSPI(45, 47, 21, 48, 40, 39);
Arduino_GFX *panel = new Arduino_AXS15231B(bus, GFX_NOT_DEFINED, 0, false, 320, 480,
                                           0, 0, 0, 0, PANEL_INIT, sizeof(PANEL_INIT));
Arduino_Canvas *tft = new Arduino_Canvas(320, 480, panel);
JPEGDEC jpeg;

static constexpr int ART_X = 10;
static constexpr int ART_Y = 52;
static constexpr int ART_W = 300;
static constexpr int ART_H = 300;
static constexpr uint16_t BG = 0x1082;
static constexpr uint16_t PANEL = 0x2125;
static constexpr uint16_t ACCENT = 0x56DF;
static constexpr uint16_t WHITE_TEXT = 0xFFFF;

// Keep BLE callbacks fast: decode/draw JPEG only from the Arduino loop.
// Separate buffers keep incoming JPEG packets from overwriting drawing data.
static constexpr size_t BUFFER_CAPACITY = 30000;
uint8_t stagedJpeg[BUFFER_CAPACITY];
uint8_t displayJpeg[BUFFER_CAPACITY];
size_t stagedLength = 0;
uint64_t stagedKey=0;
uint16_t stagedToken=0;
bool stagedFast=false;
volatile bool newJpeg = false;
portMUX_TYPE jpegLock = portMUX_INITIALIZER_UNLOCKED;

// 300x300 decode surface, 144x144 label texture, and pre-rendered 300x300 record.
uint16_t *decoded=nullptr,*label=nullptr,*recordFrame=nullptr;
int decodedW=0,decodedH=0;
uint16_t *albumBase=nullptr;
bool albumMode=false, modeDirty=true, hasCover=false, showingFallback=false;
Preferences settings;
bool settingsReady=false;
bool sdReady=false;
// Persistent v8 preferences. No clock, cassette or CD mode.
uint8_t brightnessPct=70,themeIndex=0,rpmIndex=1;
const float speeds[]={6,12,20,33.3333f};
bool crossfade=true,stillView=false,settingsOpen=false,backlightPWM=false;
uint16_t *oldLabel=nullptr,*oldAlbum=nullptr,*visibleAlbum=nullptr,*themedDeck=nullptr;
uint16_t *oldDeck=nullptr,*visibleDeck=nullptr;
uint16_t oldAccent=0xD6B4,oldPalette=0x2945,targetAccent=0xD6B4,targetPalette=0x2945;
float ambientPhase=0,wavePhase=0,waveAmplitude=0;
int pressedButton=-1;
String shownTitle,shownArtist,fadeTitle,fadeArtist;
int oldTitleOffset=0,oldArtistOffset=0;
uint32_t fadeStart=0; bool fading=false, settingsDirty=true, coverPending=false;
uint32_t pendingSince=0;
uint16_t accentColor=0xD6B4, paletteDark=0x2945;
uint16_t customAccent=0; bool customAccentEnabled=false;
// Stable 4x4 ordered dither: no time-dependent noise or flicker.
static const uint8_t bayer4[16]={0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5};
uint16_t ditherRGB(int r,int g,int b,int x,int y){
 unsigned t=bayer4[(y&3)*4+(x&3)];
 unsigned R=(constrain(r,0,255)*31*16+t*255)/(255*16);
 unsigned G=(constrain(g,0,255)*63*16+t*255)/(255*16);
 unsigned B=(constrain(b,0,255)*31*16+t*255)/(255*16);
 return (R<<11)|(G<<5)|B;
}
int red8(uint16_t c){return ((c>>11)*255+15)/31;}
int green8(uint16_t c){return (((c>>5)&63)*255+31)/63;}
int blue8(uint16_t c){return ((c&31)*255+15)/31;}
uint16_t ditherMix(uint16_t a,uint16_t b,unsigned w,int x,int y){
 unsigned q=256-w;
 return ditherRGB((red8(a)*q+red8(b)*w+128)>>8,(green8(a)*q+green8(b)*w+128)>>8,(blue8(a)*q+blue8(b)*w+128)>>8,x,y);
}
void applyBrightness(){if(backlightPWM)ledcWrite(LCD_BL,brightnessPct*255/100);}
void savePrefs(){if(!settingsReady)return;settings.putUChar("bright",brightnessPct);settings.putUChar("rpm",rpmIndex);settings.putUChar("theme",themeIndex);settings.putBool("fade",crossfade);settings.putBool("still",stillView);}

// 8-bit weighted RGB565 interpolation. All arithmetic stays within uint32_t.
uint16_t mix565(uint16_t a,uint16_t b,unsigned w){
 unsigned q=256-w;
 unsigned r=(((a>>11)*q+(b>>11)*w+128)>>8);
 unsigned g=((((a>>5)&63)*q+((b>>5)&63)*w+128)>>8);
 unsigned bl=(((a&31)*q+(b&31)*w+128)>>8);
 return (r<<11)|(g<<5)|bl;
}
uint16_t sampleArt(int x,int y,int dest){
 int side=min(decodedW,decodedH);if(side<1)return 0;
 int ox=(decodedW-side)/2,oy=(decodedH-side)/2;
 int fx=x*(side-1)*256/max(1,dest-1),fy=y*(side-1)*256/max(1,dest-1);
 int ix=fx>>8,iy=fy>>8,nx=min(ix+1,side-1),ny=min(iy+1,side-1);
 uint16_t a=mix565(decoded[(oy+iy)*300+ox+ix],decoded[(oy+iy)*300+ox+nx],fx&255);
 uint16_t b=mix565(decoded[(oy+ny)*300+ox+ix],decoded[(oy+ny)*300+ox+nx],fx&255);
 return mix565(a,b,fy&255);
}
// Pick a balanced accent from mid-tone, colorful pixels rather than white borders.
void selectPalette(){
 uint32_t r=0,g=0,b=0,total=0;
 if(hasCover&&decodedW>0&&decodedH>0){
  for(int y=0;y<decodedH;y+=12)for(int x=0;x<decodedW;x+=12){
   uint16_t c=decoded[y*300+x];int R=red8(c),G=green8(c),B=blue8(c);
   int hi=max(R,max(G,B)),lo=min(R,min(G,B)),l=(R+G+B)/3;
   if(l<20||l>238)continue;unsigned weight=1+(hi-lo)/12;
   r+=R*weight;g+=G*weight;b+=B*weight;total+=weight;
  }
 }
 uint16_t base=total?ditherRGB(r/total,g/total,b/total,0,0):0xA58D;
 if(customAccentEnabled)base=customAccent;
 paletteDark=base;
 accentColor=mix565(base,0xFFFF,118);
}
// All expensive lighting is baked into the deck when a cover/theme changes.
void buildTheme(){
 if(!themedDeck)return;
 selectPalette();memcpy(themedDeck,vinylDeck,320*480*2);
 uint16_t tint=0;unsigned strength=0;
 switch(themeIndex){case 1:tint=0xB48A;strength=94;break;case 2:tint=0xBDF7;strength=90;break;case 3:tint=0x7BEF;strength=52;break;case 4:tint=accentColor;strength=85;break;}
 for(int y=0;y<480;y++)for(int x=0;x<320;x++){
  int dx=x-156,dy=y-168,r2=dx*dx+dy*dy;uint16_t c=themedDeck[y*320+x];
  if(y>=320){ // clean lower deck replaces legacy baked-in controls
   int glow=max(0,32-abs(x-160)/8-(y-320)/6);
   c=ditherRGB(6+red8(paletteDark)*glow/256,6+green8(paletteDark)*glow/256,8+blue8(paletteDark)*glow/256,x,y);
  }else if(y<29){ // clean, quiet header; platter remains intact
   c=ditherRGB(8+red8(paletteDark)/24,8+green8(paletteDark)/24,10+blue8(paletteDark)/24,x,y);
  }else if(r2>140*140){
   int glow=constrain(26-abs(x-160)/12-abs(y-156)/20,0,26);
   c=ditherMix(c,paletteDark,glow,x,y);
  }else if(r2>65*65&&r2<137*137){
   if(strength)c=ditherMix(c,tint,strength,x,y);
   // Broad stationary warm specular light: preserve the fine baked groove texture.
   int streak=max(0,23-abs(dx+dy)/4);int radial=constrain((r2-65*65)/430,0,24);
   unsigned sheen=(unsigned)(streak*radial/24);if(sheen)c=ditherMix(c,0xD62F,sheen,x,y);
  }
  themedDeck[y*320+x]=c;
 }
 targetAccent=accentColor;targetPalette=paletteDark;
 if(!fading&&visibleDeck)memcpy(visibleDeck,themedDeck,320*480*2);
 modeDirty=true;
}
void captureFade(){
 if(!crossfade||stillView||!hasCover||!oldLabel||!oldAlbum||!visibleAlbum){fading=false;return;}
 memcpy(oldLabel,label,144*144*2);memcpy(oldAlbum,visibleAlbum,320*480*2);memcpy(oldDeck,visibleDeck,320*480*2);oldAccent=accentColor;oldPalette=paletteDark;
 fadeTitle=shownTitle;fadeArtist=shownArtist;fading=true;fadeStart=millis();
}
unsigned fadeWeight(){return fading?(unsigned)min(256UL,(millis()-fadeStart)*256UL/400UL):256;}
void updateVisibleAlbum(unsigned w){if(!visibleAlbum)return;if(w>=256||!fading)memcpy(visibleAlbum,albumBase,320*480*2);else for(int i=0;i<320*480;i++)visibleAlbum[i]=mix565(oldAlbum[i],albumBase[i],w);}
void updateVisibleDeck(unsigned w){
 if(!visibleDeck)return;
 if(!fading||w>=256){memcpy(visibleDeck,themedDeck,320*480*2);accentColor=targetAccent;paletteDark=targetPalette;}
 else {for(int i=0;i<320*480;i++)visibleDeck[i]=mix565(oldDeck[i],themedDeck[i],w);accentColor=mix565(oldAccent,targetAccent,w);paletteDark=mix565(oldPalette,targetPalette,w);}
}
// Rounded-square signed distance, used only for static composition and controls.
float roundedDistance(float x,float y,float cx,float cy,float hx,float hy,float r){
 float a=fabsf(x-cx)-(hx-r),b=fabsf(y-cy)-(hy-r);
 return sqrtf(max(a,0.f)*max(a,0.f)+max(b,0.f)*max(b,0.f))+min(max(a,b),0.f)-r;
}
// Layered artwork is generated once. A wider blur and subtle dithered fade
// provide a glass-like background without softening the foreground JPEG.
void buildAlbum(){
 if(!albumBase)return;
 for(int y=0;y<480;y++)for(int x=0;x<320;x++){
  uint16_t color=0;
  if(hasCover&&y<430){
   int sx=constrain(x+54,0,427),sy=constrain(y-3,0,427);
   uint16_t h=mix565(sampleArt(max(0,sx-9),sy,428),sampleArt(min(427,sx+9),sy,428),128);
   uint16_t v=mix565(sampleArt(sx,max(0,sy-9),428),sampleArt(sx,min(427,sy+9),428),128);
   color=mix565(sampleArt(sx,sy,428),mix565(h,v,128),164);
   unsigned dim=y<32?150:y<205?94:constrain(94+(y-205)*162/225,94,256);
   color=ditherMix(color,0,dim,x,y);
  }
  int glow=constrain(26-abs(x-160)/10-abs(y-260)/18,0,26);
  color=ditherMix(color,paletteDark,glow,x,y);
  // Soft contact shadow and a crisp floating 176px cover, 5px corner radius.
  if(x>=58&&x<262&&y>=33&&y<242){
   float sh=roundedDistance(x+.5f,y+.5f,160,135,88,88,5);
   unsigned shade=(unsigned)constrain((int)((13.f-sh)*12.f),0,150);
   color=ditherMix(color,0,shade,x,y);
   float edge=roundedDistance(x+.5f,y+.5f,160,129,88,88,5);
   unsigned coverage=(unsigned)constrain((int)((.5f-edge)*256.f),0,256);
   if(coverage){
    uint16_t art=hasCover?sampleArt(constrain(x-72,0,175),constrain(y-41,0,175),176):0x18E3;
    color=mix565(color,art,coverage);
    if(edge> -1.2f&&edge<.3f)color=mix565(color,0xFFFF,25);
   }
  }
  albumBase[y*320+x]=color;
 }
 if(!fading)updateVisibleAlbum(256);
 modeDirty=true;
}
void toggleMode(){albumMode=!albumMode;updateVisibleAlbum(fadeWeight());updateVisibleDeck(fadeWeight());modeDirty=true;if(settingsReady)settings.putBool("album",albumMode);Serial.printf("MODE: %s\n",albumMode?"Layered album":"Vinyl");}

// Vinyl deck geometry: match the 320x480 artwork assets.
static constexpr int L=144, TOP_H=320, CX=156, CY=168, LABEL_R=64;
float angle=0,omega=0,arm=0;
uint16_t grey(int c){c=constrain(c,0,255);return ((c>>3)<<11)|((c>>2)<<5)|(c>>3);}
static inline uint16_t vinylRGB565(int r,int g,int b){return ((r>>3)<<11)|((g>>2)<<5)|(b>>3);}
// Assets are memory-mapped flash on ESP32-S3. The library's RGB bitmap
// overload reads these pixels without altering them.
void vinylRestore(int y,int h){tft->draw16bitRGBBitmap(0,y,visibleDeck+y*320,320,h);}
void clearLabel(){captureFade();for(int i=0;i<L*L;i++)label[i]=0x18E3;hasCover=false;buildTheme();buildAlbum();}
int jpegBlock(JPEGDRAW* b){
 int w=b->iWidthUsed>0?min(b->iWidthUsed,b->iWidth):b->iWidth;
 for(int y=0;y<b->iHeight;y++)for(int x=0;x<w;x++){
  int xx=b->x+x,yy=b->y+y;
  if(xx>=0&&xx<300&&yy>=0&&yy<300)decoded[yy*300+xx]=b->pPixels[y*b->iWidth+x];
 }
 return 1;
}
bool drawJPEG(uint8_t* data,size_t len){
 if(!jpeg.openRAM(data,(int)len,jpegBlock))return false;
 int w=jpeg.getWidth(),h=jpeg.getHeight(),div=1,opt=0;
 if(w>300||h>300){div=2;opt=JPEG_SCALE_HALF;}
 if((w+div-1)/div>300||(h+div-1)/div>300){div=4;opt=JPEG_SCALE_QUARTER;}
 if((w+div-1)/div>300||(h+div-1)/div>300){div=8;opt=JPEG_SCALE_EIGHTH;}
 decodedW=(w+div-1)/div;decodedH=(h+div-1)/div;
 if(decodedW>300||decodedH>300||decodedW<1||decodedH<1){jpeg.close();return false;}
 memset(decoded,0,300*300*2);jpeg.setPixelType(RGB565_LITTLE_ENDIAN);
 int ok=jpeg.decode(0,0,opt);jpeg.close();if(!ok)return false;
 captureFade();
 for(int y=0;y<L;y++)for(int x=0;x<L;x++)label[y*L+x]=sampleArt(x,y,L);
 hasCover=true;showingFallback=false;coverPending=false;buildTheme();buildAlbum();if(fading)fadeStart=millis();
 Serial.printf("V10 JPEG decoded: %dx%d\n",decodedW,decodedH);return true;
}
// Display-only fallback: never publish a cache hit or write this fallback under a song key.
// Called only from setup/loop, outside of any active use of displayJpeg.
void showDefaultArtwork(){
 if(showingFallback&&hasCover){coverPending=false;modeDirty=true;return;}
 static_assert(sizeof(DEFAULT_ART)<=BUFFER_CAPACITY,"Fallback JPEG exceeds buffer");
 memcpy(displayJpeg,DEFAULT_ART,sizeof(DEFAULT_ART));
 if(drawJPEG(displayJpeg,sizeof(DEFAULT_ART))){showingFallback=true;Serial.println("ART: default artwork");}
 else {clearLabel();showingFallback=false;coverPending=false;Serial.println("ART: fallback JPEG decode failed");}
 modeDirty=true;
}
const Glyph* glyphFor(uint16_t c,bool regular=false){const Glyph* bank=regular?glyphsRegular:glyphs;int lo=0,hi=(int)(sizeof(glyphs)/sizeof(glyphs[0]))-1;while(lo<=hi){int mid=(lo+hi)/2;if(bank[mid].cp==c)return &bank[mid];if(bank[mid].cp<c)lo=mid+1;else hi=mid-1;}return nullptr;}
uint16_t nextCode(const String& s,int& i){uint8_t a=s[i++];if(a<128)return a;if((a&224)==192&&i<(int)s.length())return ((a&31)<<6)|((uint8_t)s[i++]&63);if((a&240)==224&&i+1<(int)s.length()){uint8_t b=s[i++],c=s[i++];return ((a&15)<<12)|((b&63)<<6)|(c&63);}while(i<(int)s.length()&&((uint8_t)s[i]&192)==128)i++;return '?';}
int scaledWidth(const String& s,int scale,bool regular=false){int w=0;for(int i=0;i<(int)s.length();){const Glyph* g=glyphFor(nextCode(s,i),regular);if(!g)g=glyphFor('?',regular);if(g)w+=max(1,(g->advance*scale+128)/256);}return w;}
int textWidth(const String& s){return scaledWidth(s,256);}
int glyphAlpha(const Glyph* g,int x,int y){int k=y*GW+x;uint8_t v=g->px[k/2];return (k&1)?v&15:v>>4;}
uint16_t uiBackground(int x,int y){return albumMode?visibleAlbum[y*320+x]:visibleDeck[y*320+x];}
void textClipped(const String& s,int x,int y,int left,int right,int brightness,int scale,bool scroll,bool regular=false,unsigned opacity=256,int solid=-1){
 int sw=(GW*scale+128)/256,sh=(GH*scale+128)/256;
 for(int i=0;i<(int)s.length()&&x<right;){const Glyph* g=glyphFor(nextCode(s,i),regular);if(!g)g=glyphFor('?',regular);if(!g)continue;
  if(x+sw>left){for(int yy=0;yy<sh;yy++)for(int xx=0;xx<sw;xx++){
   int px=x+xx,py=y+yy;if(px<left||px>=right||py<0||py>=480)continue;
   int fx=xx*(GW-1)*256/max(1,sw-1),fy=yy*(GH-1)*256/max(1,sh-1),ix=fx>>8,iy=fy>>8;
   int nx=min(ix+1,GW-1),ny=min(iy+1,GH-1),wx=fx&255,wy=fy&255;
   int a=glyphAlpha(g,ix,iy)*(256-wx)+glyphAlpha(g,nx,iy)*wx;
   int b=glyphAlpha(g,ix,ny)*(256-wx)+glyphAlpha(g,nx,ny)*wx;
   unsigned alpha=min(256U,(unsigned)((a*(256-wy)+b*wy+1920)/3840));
   if(scroll){int edge=min(px-left,right-1-px);alpha=alpha*constrain(edge,0,12)/12;}alpha=alpha*opacity/256;
   if(alpha)tft->drawPixel(px,py,mix565(solid>=0?(uint16_t)solid:uiBackground(px,py),grey(brightness),alpha));
  }}x+=max(1,(g->advance*scale+128)/256);
 }
}
int marqueeOffset(int width,uint32_t age){if(width<=284||age<1200)return 0;return (int)((age-1200)*0.001f*MARQUEE_PX_PER_SEC)%(width+38);}
void drawMarquee(const String& s,int y,int height,int brightness,int width,int offset,int scale,bool regular,unsigned opacity){
 bool scroll=width>284;int start=scroll?18-offset:max(18,(320-width)/2),yy=y+(height-(GH*scale+128)/256)/2;
 textClipped(s,start,yy,18,302,brightness,scale,scroll,regular,opacity);
 if(scroll&&!stillView)textClipped(s,18-offset+width+38,yy,18,302,brightness,scale,true,regular,opacity);
}
void marqueeLine(const String& s,int y,int brightness,int width,int offset,int scale){
 bool regular=y>=350;int h=regular?26:30;
 if(!albumMode)vinylRestore(y,h);else tft->draw16bitRGBBitmap(0,y,visibleAlbum+y*320,320,h);
 unsigned w=fadeWeight();const String& prior=regular?fadeArtist:fadeTitle;
 if(fading&&prior!=s&&w<256){int sc=regular?scale:(textWidth(prior)>284?220:240);drawMarquee(prior,y,h,brightness,scaledWidth(prior,sc,regular),regular?oldArtistOffset:oldTitleOffset,sc,regular,256-w);}
 drawMarquee(s,y,h,brightness,width,offset,scale,regular,(fading&&prior!=s)?w:256);
}
// Slowly moving album-tinted light ONLY behind the platter. Fixed ordered dither
// keeps the motion subtle and avoids modifying the record texture or label.
void ambientVinyl(){
 if(stillView)return;
 int x1=160+(int)(110*sinf(ambientPhase)),y1=125+(int)(85*cosf(ambientPhase*.73f));
 int x2=160+(int)(112*cosf(ambientPhase*.81f)),y2=190+(int)(90*sinf(ambientPhase*.61f));
 for(int y=29;y<TOP_H;y++)for(int x=0;x<320;x++){
  int dx=x-CX,dy=y-CY,r=dx*dx+dy*dy;if(r<141*141)continue;
  int a=max(0,42-(abs(x-x1)+abs(y-y1))/5),b=max(0,27-(abs(x-x2)+abs(y-y2))/6);
  unsigned w=(unsigned)min(58,a+b);w=w*constrain((r-141*141)/100,0,24)/24;
  if(w)recordFrame[y*320+x]=ditherMix(recordFrame[y*320+x],paletteDark,w,x,y);
 }
}
// Static light reflections remain fixed while the circular album label rotates.
// Blend only the label and sparse tonearm pixels into the pre-rendered deck.
void drawRecord(float angle,float arm){
 memcpy(recordFrame,visibleDeck,320*TOP_H*2);
 ambientVinyl();
 unsigned fw=fadeWeight();
 const float scale=(float)(L-2)/(2*LABEL_R);
 int cs=lroundf(cosf(angle)*scale*16384),sn=lroundf(sinf(angle)*scale*16384);
 for(int y=-LABEL_R;y<LABEL_R;y++){
  int sx=-LABEL_R*cs+y*sn,sy=LABEL_R*sn+y*cs;
  for(int x=-LABEL_R;x<LABEL_R;x++,sx+=cs,sy-=sn){
   int r2=x*x+y*y;if(r2>LABEL_R*LABEL_R)continue;
   int u=(sx>>14)+L/2,v=(sy>>14)+L/2;
   if(u>=0&&u<L&&v>=0&&v<L){
    int u1=min(u+1,L-1),v1=min(v+1,L-1);unsigned wx=(sx&16383)>>6,wy=(sy&16383)>>6;
    uint16_t p=mix565(mix565(label[v*L+u],label[v*L+u1],wx),mix565(label[v1*L+u],label[v1*L+u1],wx),wy);
    if(fw<256){uint16_t q=mix565(mix565(oldLabel[v*L+u],oldLabel[v*L+u1],wx),mix565(oldLabel[v1*L+u],oldLabel[v1*L+u1],wx),wy);p=mix565(q,p,fw);}
    unsigned edge=constrain((int)((LABEL_R*LABEL_R+LABEL_R-r2)*256/(2*LABEL_R)),0,256);
    int i=(CY+y)*320+CX+x;recordFrame[i]=mix565(recordFrame[i],p,edge);
   }
  }
 }
 // Refined fixed specular accents on the metallic spindle. The pre-rendered
 // groove texture remains fixed relative to the light source.
 // Metal spindle: highlight stays fixed, like a real lit turntable.
 for(int y=-4;y<=4;y++)for(int x=-4;x<=4;x++){
  int r2=x*x+y*y;if(r2>17)continue;
  int k=constrain(151-16*x-17*y+((x+y)%2)*7,52,250);
  uint16_t c=vinylRGB565(min(255,k+7),k,max(0,k-12));
  int i=(CY+y)*320+CX+x;
  recordFrame[i]=mix565(recordFrame[i],c,r2>=13?175:256);
 }
 int f=constrain((int)lroundf(arm*16),0,16);
 const ArmPixel* pixels=armFrames[f];
 for(int i=0;i<armCounts[f];i++){
  const ArmPixel &p=pixels[i];int pos=p.pos;
  int j=(pos/145)*320+175+pos%145;
  recordFrame[j]=mix565(recordFrame[j],p.color,(unsigned)p.alpha+(p.alpha==255));
 }
 tft->draw16bitRGBBitmap(0,0,recordFrame,320,TOP_H);
}
// Simulated glass: translucent fill sampled against the real background,
// a thin antialiased edge, and a subtle top specular highlight.
void glassShape(int x,int y,int w,int h,int radius,bool selected){
 float cx=x+w*.5f,cy=y+h*.5f;
 for(int py=max(0,y-1);py<min(480,y+h+1);py++)for(int px=max(0,x-1);px<min(320,x+w+1);px++){
  float d=roundedDistance(px+.5f,py+.5f,cx,cy,w*.5f,h*.5f,radius);
  unsigned a=constrain((int)((.5f-d)*256.f),0,256);if(!a)continue;
  uint16_t bg=uiBackground(px,py);
  unsigned shine=constrain((y+h-py)*45/max(1,h),0,45);
  uint16_t c=ditherMix(bg,paletteDark,selected?112:40,px,py);
  c=ditherMix(c,0xFFFF,(selected?30:10)+shine,px,py);
  if(d>-1.1f)c=mix565(c,accentColor,selected?120:58);
  tft->drawPixel(px,py,mix565(bg,c,a));
 }
}
void restoreStrip(int y,int h){tft->draw16bitRGBBitmap(0,y,(albumMode?visibleAlbum:visibleDeck)+y*320,320,h);}
void drawProgress(bool active,float progress,float elapsed,float duration){
 restoreStrip(376,28);
 int end=22+(int)lroundf(276*constrain(progress,0.f,1.f));
 if(duration<=0)end=22;
 // A continuously interpolated sine wave, tapered at start and thumb.
 // No fake audio amplitude: wave phase is decorative and driven by playback.
 uint16_t dim=mix565(paletteDark,0xFFFF,36),bright=accentColor;
 for(int x=17;x<=303;x++){
  float wx=(float)x;float center=383.f;
  if(x<end&&x>=22&&duration>0&&!stillView){float edge=min(1.f,min((x-22)/9.f,(end-x)/9.f));center+=waveAmplitude*edge*sinf((x-22)*.185f-wavePhase);}
  for(int y=376;y<391;y++){
   float d=fabsf(y+.5f-center);float dx=max(0.f,max(22.f-wx,wx-298.f));
   float dist=sqrtf(d*d+dx*dx);unsigned a=(unsigned)constrain((int)((2.1f-dist)*256.f),0,256);
   uint16_t c=x<end?bright:dim;
   if(duration>0){float tx=x+.5f-end,ty=y+.5f-383.f;float r=sqrtf(tx*tx+ty*ty);unsigned thumb=(unsigned)constrain((int)((5.2f-r)*256.f),0,256);if(thumb>a){a=thumb;c=0xEF7D;}}
   if(a)tft->drawPixel(x,y,mix565(uiBackground(x,y),c,a));
  }
 }
 if(duration>0){char tm[20];int e=max(0,(int)elapsed),d=max(0,(int)duration),rem=max(0,d-e);const int scale=145;
  snprintf(tm,sizeof(tm),"%02d:%02d",e/60,e%60);textClipped(String(tm),22,388,22,150,190,scale,false,true);
  snprintf(tm,sizeof(tm),"-%02d:%02d",rem/60,rem%60);int width=scaledWidth(String(tm),scale,true);textClipped(String(tm),298-width,388,170,302,190,scale,false,true);
 }
}
void iconStroke(float ax,float ay,float bx,float by,float thickness,uint16_t c){
 int left=max(0,(int)floorf(min(ax,bx)-thickness-1)),right=min(319,(int)ceilf(max(ax,bx)+thickness+1));
 int top=max(0,(int)floorf(min(ay,by)-thickness-1)),bottom=min(479,(int)ceilf(max(ay,by)+thickness+1));float dx=bx-ax,dy=by-ay;
 for(int y=top;y<=bottom;y++)for(int x=left;x<=right;x++){
  float t=constrain(((x+.5f-ax)*dx+(y+.5f-ay)*dy)/max(.001f,dx*dx+dy*dy),0.f,1.f);
  float u=x+.5f-ax-t*dx,v=y+.5f-ay-t*dy;
  unsigned a=(unsigned)constrain((int)((thickness*.5f+.5f-sqrtf(u*u+v*v))*256.f),0,256);
  // Blend against the glass button's approximate fill (not black).
  if(a)tft->drawPixel(x,y,mix565(mix565(uiBackground(x,y),paletteDark,100),c,a));
 }
}
// Rounded triangular playback glyph; inset core with a soft 1px edge.
void iconTriangle(float ax,float ay,float bx,float by,float cx,float cy,uint16_t color){
 float vx[3]={ax,bx,cx},vy[3]={ay,by,cy};
 int l=max(0,(int)floorf(min(ax,min(bx,cx))-2)),r=min(319,(int)ceilf(max(ax,max(bx,cx))+2));
 int t=max(0,(int)floorf(min(ay,min(by,cy))-2)),b=min(479,(int)ceilf(max(ay,max(by,cy))+2));
 for(int y=t;y<=b;y++)for(int x=l;x<=r;x++){
  float dist2=1e9f,px=x+.5f,py=y+.5f;bool pos=false,neg=false;
  for(int j=0;j<3;j++){int k=(j+1)%3;float dx=vx[k]-vx[j],dy=vy[k]-vy[j],ux=px-vx[j],uy=py-vy[j];float cross=dx*uy-dy*ux;pos|=cross>0;neg|=cross<0;
   float q=constrain((ux*dx+uy*dy)/max(.001f,dx*dx+dy*dy),0.f,1.f);float ex=ux-q*dx,ey=uy-q*dy;dist2=min(dist2,ex*ex+ey*ey);}
  float d=sqrtf(dist2);if(!(pos&&neg))d=-d;
  unsigned a=(unsigned)constrain((int)((1.3f-d)*256.f),0,256);if(a)tft->drawPixel(x,y,mix565(mix565(uiBackground(x,y),paletteDark,100),color,a));
 }
}
void drawControls(bool playing,bool connected,float progress,float elapsed,float duration){
 uint16_t c=connected?0xEF3D:0x7BEF;
 glassShape(63,405,46,44,21,pressedButton==86);glassShape(137,404,46,46,23,true);glassShape(211,405,46,44,21,pressedButton==234);
 if(pressedButton==160)tft->drawRoundRect(138,405,44,44,22,accentColor);
 iconStroke(76,418,76,436,3.4f,c);iconStroke(241,418,241,436,3.4f,c);
 iconTriangle(82,427,93,419,93,435,c);iconTriangle(236,427,225,419,225,435,c);
 if(playing){iconStroke(154,418,154,436,5.f,c);iconStroke(165,418,165,436,5.f,c);}
 else {iconTriangle(155,418,155,436,170,427,c);}
}
void drawVinylControls(bool playing,bool connected,float progress,float elapsed,float duration){drawControls(playing,connected,progress,elapsed,duration);}
void drawModeSelector(){
 const uint16_t bright=0xEF3B,muted=0x9CF3;
 glassShape(65,454,190,23,11,false);
 int sx=albumMode?160:66;glassShape(sx,455,94,21,10,true);
 uint16_t vc=albumMode?muted:bright,ac=albumMode?bright:muted;
 tft->fillCircle(86,465,5,vc);tft->fillCircle(86,465,2,paletteDark);
 tft->drawRoundRect(179,460,12,10,1,ac);tft->drawLine(180,468,184,464,ac);tft->drawLine(184,464,189,468,ac);
 textClipped(String("Vinyl"),99,456,97,158,albumMode?155:240,139,false,true);
 textClipped(String("Album"),198,456,196,253,albumMode?240:155,139,false,true);
}
NimBLEClient* amsClient = nullptr;
NimBLECharacteristic* titleCharacteristic = nullptr;
NimBLECharacteristic* artistCharacteristic = nullptr;
NimBLECharacteristic* cacheCharacteristic = nullptr;
NimBLECharacteristic* ackCharacteristic = nullptr;

volatile bool amsReady = false;
NimBLERemoteCharacteristic* remoteCommand=nullptr;
bool playing=false; float playbackRate=0,elapsedBase=0,duration=0;uint32_t playbackStamp=0;
QueueHandle_t commandQueue=nullptr;
volatile bool commandReady=false;
static const uint8_t AMS_PLAY=0,AMS_PAUSE=1,AMS_TOGGLE=2,AMS_NEXT=3,AMS_PREV=4,AMS_REPEAT=7,AMS_SHUFFLE=8;
static uint32_t feedbackUntil=0;
static int feedbackCommand=-1;
volatile uint32_t supportedMask=0; volatile bool gotCommandList=false;
void onCommandList(NimBLERemoteCharacteristic*,uint8_t* d,size_t n,bool){uint32_t m=0;for(size_t i=0;i<n;i++)if(d[i]<32)m|=1UL<<d[i];supportedMask=m;gotCommandList=true;Serial.printf("AMS supported command mask: 0x%08lX (%u commands)\n",(unsigned long)m,(unsigned)n);}

bool extraSupported(uint8_t c){return amsReady&&commandReady&&gotCommandList&&(supportedMask&(1UL<<c));}
void drawExtras(){
 int y=427;
 uint16_t c=0xC618;
 if(extraSupported(AMS_SHUFFLE)){tft->drawLine(16,y-7,32,y+7,c);tft->drawLine(16,y+7,32,y-7,c);tft->fillTriangle(32,y-11,39,y-7,32,y-3,c);tft->fillTriangle(32,y+3,39,y+7,32,y+11,c);}
 if(extraSupported(AMS_REPEAT)){tft->drawRoundRect(281,y-8,23,16,4,c);tft->fillTriangle(299,y-12,307,y-8,299,y-4,c);tft->fillTriangle(285,y+4,277,y+8,285,y+12,c);}
}
void drawGear(){glassShape(264,3,52,26,8,false);textClipped(String("SET"),278,6,266,314,214,139,false,true);}
void drawHeader(){
 // Restore header before dynamic indicators to avoid stale loading text.
 tft->draw16bitRGBBitmap(0,0,albumMode?visibleAlbum:visibleDeck,320,29);
 textClipped(String(albumMode?"ALBUM":"VINYL"),18,5,16,80,190,139,false,true);
 if(!amsReady)textClipped(String("BLE off"),83,6,82,131,170,128,false,true);
 if(!sdReady)textClipped(String("SD off"),134,6,133,190,170,128,false,true);
 if(coverPending)textClipped(String("Loading"),193,6,192,261,170,128,false,true);
 drawGear();
}
void drawSettings(){
 const uint16_t bg=0x0841,card=0x18E3;tft->fillScreen(bg);
 textClipped(String("Settings"),18,6,12,240,245,250,false,false,256,bg);
 tft->fillRoundRect(249,8,62,32,12,card);textClipped(String("DONE"),259,13,249,311,215,150,false,true,256,card);
 const char* themes[]={"Classic black","Champagne gold","Brushed silver","Smoked translucent","Album color"};
 const char* names[]={"Vinyl speed","Brightness","Record finish","Artwork crossfade","Still display","Display mode"};
 String vals[]={String(speeds[rpmIndex],rpmIndex==3?1:0)+" RPM",String(brightnessPct)+"%",String(themes[themeIndex]),String(crossfade?"ON":"OFF"),String(stillView?"ON":"OFF"),String(albumMode?"Album":"Vinyl")};
 for(int i=0;i<6;i++){int y=55+i*62;tft->fillRoundRect(9,y,302,55,10,card);
  textClipped(String(names[i]),20,y+3,15,305,156,150,false,true,256,card);
  textClipped(vals[i],52,y+23,48,274,240,195,false,false,256,card);
  if(i<3){textClipped(String("-"),22,y+22,15,45,235,205,false,false,256,card);textClipped(String("+"),282,y+22,278,306,235,205,false,false,256,card);}
  else {tft->fillRoundRect(266,y+29,29,14,7,0x39E7);if((i==3&&crossfade)||(i==4&&stillView)||(i==5&&albumMode))tft->fillCircle(287,y+36,6,accentColor);else tft->fillCircle(274,y+36,6,0xBDF7);}
 }
 textClipped(String("Saved automatically"),18,438,12,310,175,145,false,true,256,bg);
 textClipped(String("Adjust while stationary"),18,454,12,310,150,138,false,true,256,bg);
 tft->flush();settingsDirty=false;
}
void settingsTap(int x,int y){
 if(y<48){settingsOpen=false;modeDirty=true;return;}
 int row=(y-55)/62;if(y<55||row<0||row>5||(y-55)%62>=55)return;
 int dir=x<160?-1:1;
 if(row==0){rpmIndex=(rpmIndex+4+dir)%4;VINYL_RPM=speeds[rpmIndex];}
 if(row==1){brightnessPct=constrain((int)brightnessPct+dir*10,10,100);applyBrightness();}
 if(row==2){themeIndex=(themeIndex+5+dir)%5;buildTheme();}
 if(row==3){crossfade=!crossfade;if(!crossfade){fading=false;updateVisibleAlbum(256);updateVisibleDeck(256);}}
 if(row==4){stillView=!stillView;if(stillView){fading=false;updateVisibleAlbum(256);updateVisibleDeck(256);}}
 if(row==5)toggleMode();
 savePrefs();settingsDirty=true;
}
unsigned long lastAMSAttempt = 0;
String songTitle, songArtist;
SemaphoreHandle_t metadataMutex = nullptr;
String lastSentTitle, lastSentArtist;

// Legacy protocol remains supported, but only keyed/checksummed v5 artwork is cached.
static constexpr size_t MAX_ART_BYTES = BUFFER_CAPACITY;
uint8_t artwork[MAX_ART_BYTES];
size_t expectedBytes=0,receivedBytes=0;
bool receivingArtwork=false,fastTransfer=false;
uint64_t receiveKey=0;uint16_t receiveToken=0,receiveOwner=0;
uint32_t receiveCRC=0,receiveStarted=0,receiveLast=0;
uint64_t currentTrackKey=0;

uint32_t sdHits=0,ramHits=0,cacheMisses=0,cacheWrites=0;
static constexpr int RAM_SLOTS=4;
struct RamArt{uint64_t key=0;size_t len=0;uint32_t stamp=0;uint8_t* data=nullptr;};
RamArt ramArt[RAM_SLOTS];
uint32_t cacheStamp=0;
uint16_t read16(const uint8_t* p){return (uint16_t)p[0]|((uint16_t)p[1]<<8);}
uint32_t read32(const uint8_t* p){uint32_t v=0;for(int i=0;i<4;i++)v|=(uint32_t)p[i]<<(8*i);return v;}
uint64_t read64(const uint8_t* p){uint64_t v=0;for(int i=0;i<8;i++)v|=(uint64_t)p[i]<<(8*i);return v;}
void putLE(uint8_t* p,uint64_t v,int n){for(int i=0;i<n;i++)p[i]=(uint8_t)(v>>(8*i));}
uint32_t crc32Art(const uint8_t* p,size_t n){uint32_t crc=0xffffffffUL;for(size_t i=0;i<n;i++){crc^=p[i];for(int b=0;b<8;b++)crc=(crc>>1)^((crc&1)?0xedb88320UL:0);}return ~crc;}
uint64_t trackKey(String title,String artist){
 title.trim();artist.trim();if(!title.length()||!artist.length())return 0;
 uint64_t h=14695981039346656037ULL;
 for(size_t i=0;i<title.length();i++){h^=(uint8_t)title[i];h*=1099511628211ULL;}
 h^=0;h*=1099511628211ULL;
 for(size_t i=0;i<artist.length();i++){h^=(uint8_t)artist[i];h*=1099511628211ULL;}
 return h?h:1;
}
bool validJpeg(const uint8_t* p,size_t n){return n>=4&&n<=MAX_ART_BYTES&&p[0]==255&&p[1]==216&&p[n-2]==255&&p[n-1]==217;}
void cacheStatus(bool hit,uint64_t key){if(!cacheCharacteristic)return;uint8_t msg[9];msg[0]=hit?1:0;putLE(msg+1,key,8);cacheCharacteristic->setValue(msg,sizeof(msg));cacheCharacteristic->notify();}
void sendArtAck(bool ok,uint64_t key,uint16_t token){if(!ackCharacteristic)return;uint8_t msg[11];msg[0]=ok?1:0;putLE(msg+1,key,8);putLE(msg+9,token,2);ackCharacteristic->setValue(msg,sizeof(msg));ackCharacteristic->notify();}
String cachePath(uint64_t key){char path[56];snprintf(path,sizeof(path),"/vinyl6/%02x/%016llx.jpg",(unsigned)(key>>56),(unsigned long long)key);return String(path);}
void initCache(){
 for(int i=0;i<RAM_SLOTS;i++)ramArt[i].data=(uint8_t*)ps_malloc(MAX_ART_BYTES);
 // Vendor SD_MMC mapping, 1-bit mode. Never format the owner's card.
 if(!SD_MMC.setPins(12,11,13)){Serial.println("SD: pin setup failed; using RAM/iPhone cache");return;}
 if(!SD_MMC.begin("/sdcard",true,false)||SD_MMC.cardType()==CARD_NONE){Serial.println("SD: mount failed; using RAM/iPhone cache");return;}
 sdReady=SD_MMC.exists("/vinyl6")||SD_MMC.mkdir("/vinyl6");
 // Optional theme override: six ASCII hex digits in /vinyl9_accent.txt.
 File theme=SD_MMC.open("/vinyl9_accent.txt",FILE_READ);
 if(theme){char hex[9]={0};size_t n=theme.read((uint8_t*)hex,8);theme.close();
  int first=hex[0]=='#'?1:0;bool ok=n>=(size_t)(first+6);unsigned rgb=0;
  for(int i=first;i<first+6&&ok;i++){char ch=hex[i];int v=ch>='0'&&ch<='9'?ch-'0':ch>='a'&&ch<='f'?ch-'a'+10:ch>='A'&&ch<='F'?ch-'A'+10:-1;if(v<0)ok=false;else rgb=(rgb<<4)|v;}
  if(ok){customAccent=ditherRGB(rgb>>16,(rgb>>8)&255,rgb&255,0,0);customAccentEnabled=true;Serial.println("V9: custom SD accent loaded");}
 }
 Serial.printf("SD: %s, total %llu MiB, used %llu MiB\n",sdReady?"mounted":"cache folder unavailable",(unsigned long long)(SD_MMC.totalBytes()/1048576ULL),(unsigned long long)(SD_MMC.usedBytes()/1048576ULL));
}
void rememberRAM(uint64_t key,const uint8_t* data,size_t n){
 if(!key||!validJpeg(data,n))return;
 int slot=-1;for(int i=0;i<RAM_SLOTS;i++){if(!ramArt[i].data)continue;if(ramArt[i].key==key){slot=i;break;}if(slot<0||ramArt[i].stamp<ramArt[slot].stamp)slot=i;}
 if(slot>=0){memcpy(ramArt[slot].data,data,n);ramArt[slot].key=key;ramArt[slot].len=n;ramArt[slot].stamp=++cacheStamp;}
}
// Disk format: four-byte CRC32 followed by JPEG. Only our private folder is modified.
void rememberSD(uint64_t key,const uint8_t* data,size_t n){
 if(!sdReady||!key||!validJpeg(data,n))return;
 String path=cachePath(key);String dir=path.substring(0,path.lastIndexOf('/'));
 if(!SD_MMC.exists(dir.c_str())&&!SD_MMC.mkdir(dir.c_str())){Serial.println("SD: mkdir failed");return;}
 String tmp=path+".tmp";SD_MMC.remove(tmp.c_str());
 File f=SD_MMC.open(tmp.c_str(),FILE_WRITE);if(!f){Serial.println("SD: write open failed");return;}
 uint8_t hdr[4];putLE(hdr,crc32Art(data,n),4);bool ok=f.write(hdr,4)==4&&f.write(data,n)==n;f.flush();f.close();
 if(ok){if(SD_MMC.exists(path.c_str()))SD_MMC.remove(path.c_str());ok=SD_MMC.rename(tmp.c_str(),path.c_str());}
 if(ok){cacheWrites++;Serial.printf("SD SAVE %016llx (%u bytes)\n",(unsigned long long)key,(unsigned)n);}else{SD_MMC.remove(tmp.c_str());Serial.println("SD: save failed");}
}
bool loadCached(uint64_t key){
 if(!key)return false;
 uint32_t t=millis();
 for(int i=0;i<RAM_SLOTS;i++)if(ramArt[i].data&&ramArt[i].key==key&&ramArt[i].len){
  if(drawJPEG(ramArt[i].data,ramArt[i].len)&&decodedW>=300&&decodedH>=300){ramArt[i].stamp=++cacheStamp;ramHits++;Serial.printf("RAM HIT %016llx (%lu ms)\n",(unsigned long long)key,(unsigned long)(millis()-t));return true;}
  ramArt[i].key=0;ramArt[i].len=0;
 }
 if(sdReady){String path=cachePath(key);File f=SD_MMC.open(path.c_str(),FILE_READ);if(f){size_t len=f.size();uint8_t hdr[4];
  bool ok=len>=8&&len<=MAX_ART_BYTES+4&&f.read(hdr,4)==4&&f.read(displayJpeg,len-4)==len-4;f.close();
  if(ok&&validJpeg(displayJpeg,len-4)&&read32(hdr)==crc32Art(displayJpeg,len-4)&&drawJPEG(displayJpeg,len-4)&&decodedW>=300&&decodedH>=300){
   rememberRAM(key,displayJpeg,len-4);sdHits++;Serial.printf("SD HIT %016llx (%lu ms)\n",(unsigned long long)key,(unsigned long)(millis()-t));return true;
  }
  Serial.println("SD: invalid cached file; will request fresh artwork");
 }}
 cacheMisses++;Serial.printf("CACHE MISS %016llx\n",(unsigned long long)key);return false;
}
// v5 packet protocol (all integers little-endian):
// 0x11 key64 length32 crc32 token16; 0x12 offset16 JPEG data; 0x13 token16.
// START and FINISH use acknowledged writes, data may use Write Without Response.
// A separate 11-byte notification confirms JPEG decode and identifies transaction.
class ArtworkCallbacks : public NimBLECharacteristicCallbacks {
 void onWrite(NimBLECharacteristic* characteristic,NimBLEConnInfo& connection) override {
  NimBLEAttValue value=characteristic->getValue();const uint8_t* b=value.data();size_t n=value.size();if(!n)return;
  if(b[0]==0x11&&n==19){
   fastTransfer=true;receiveOwner=connection.getConnHandle();receiveKey=read64(b+1);expectedBytes=read32(b+9);receiveCRC=read32(b+13);receiveToken=read16(b+17);
   receivedBytes=0;receiveStarted=receiveLast=millis();receivingArtwork=expectedBytes>=4&&expectedBytes<=MAX_ART_BYTES;
   Serial.printf("FAST START %016llx: %u bytes\n",(unsigned long long)receiveKey,(unsigned)expectedBytes);return;
  }
  if(b[0]==0x01&&n==5){fastTransfer=false;receiveOwner=connection.getConnHandle();receiveKey=0;expectedBytes=read32(b+1);receivedBytes=0;receiveStarted=receiveLast=millis();receivingArtwork=expectedBytes>=4&&expectedBytes<=MAX_ART_BYTES;return;}
  if(connection.getConnHandle()!=receiveOwner)return;
  if(receivingArtwork&&millis()-receiveLast>15000)receivingArtwork=false;
  if((b[0]==0x12&&fastTransfer)||(b[0]==0x02&&!fastTransfer)){
   if(!receivingArtwork)return;size_t hdr=fastTransfer?3:1;
   if(n<=hdr||(fastTransfer&&read16(b+1)!=receivedBytes)||n-hdr>expectedBytes-receivedBytes){receivingArtwork=false;return;}
   memcpy(artwork+receivedBytes,b+hdr,n-hdr);receivedBytes+=n-hdr;receiveLast=millis();return;
  }
  bool finish=(!fastTransfer&&b[0]==0x03&&n==1)||(fastTransfer&&b[0]==0x13&&n==3&&read16(b+1)==receiveToken);
  if(!finish)return;
  bool ok=receivingArtwork&&receivedBytes==expectedBytes&&validJpeg(artwork,receivedBytes)&&(!fastTransfer||crc32Art(artwork,receivedBytes)==receiveCRC);
  receivingArtwork=false;
  if(!ok){Serial.printf("ART ERROR: invalid data (%u/%u)\n",(unsigned)receivedBytes,(unsigned)expectedBytes);if(fastTransfer)sendArtAck(false,receiveKey,receiveToken);return;}
  bool queued=false;
  portENTER_CRITICAL(&jpegLock);
  if(!newJpeg){memcpy(stagedJpeg,artwork,receivedBytes);stagedLength=receivedBytes;stagedKey=receiveKey;stagedToken=receiveToken;stagedFast=fastTransfer;newJpeg=true;queued=true;}
  portEXIT_CRITICAL(&jpegLock);
  if(!queued){if(fastTransfer)sendArtAck(false,receiveKey,receiveToken);return;}
  Serial.printf("ART RECEIVED %u bytes in %lu ms%s\n",(unsigned)receivedBytes,(unsigned long)(millis()-receiveStarted),fastTransfer?" (CRC OK)":" (legacy)");
 }
};

ArtworkCallbacks artworkCallbacks;

void onMusicUpdate(NimBLERemoteCharacteristic* characteristic,
                   uint8_t* data, size_t length, bool isNotify) {
  if (length < 3) return;
  uint8_t entity = data[0], attribute = data[1];
  String value;
  for (size_t i = 3; i < length; ++i) value += (char)data[i];
  if (entity == 2 && attribute == 0) { // Track artist
    xSemaphoreTake(metadataMutex, portMAX_DELAY);
    songArtist = value;
    xSemaphoreGive(metadataMutex);
    Serial.print("Artist: "); Serial.println(value);
  } else if (entity == 2 && attribute == 2) { // Track title
    xSemaphoreTake(metadataMutex, portMAX_DELAY);
    songTitle = value;
    xSemaphoreGive(metadataMutex);
    Serial.print("Song: "); Serial.println(value);
  } else if(entity==2 && attribute==3){
    xSemaphoreTake(metadataMutex,portMAX_DELAY);duration=max(0.0f,value.toFloat());xSemaphoreGive(metadataMutex);
  } else if(entity==0 && attribute==1){
    int state;float rate,elapsed;
    if(sscanf(value.c_str(),"%d,%f,%f",&state,&rate,&elapsed)==3&&isfinite(rate)&&isfinite(elapsed)){
      xSemaphoreTake(metadataMutex,portMAX_DELAY);playing=state==1;playbackRate=rate;elapsedBase=max(0.0f,elapsed);playbackStamp=millis();xSemaphoreGive(metadataMutex);
    }
  } else if (entity == 0 && attribute == 0) {
    Serial.print("Player: "); Serial.println(value);
  }
}

class PhoneCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* server, NimBLEConnInfo& info) override {
    Serial.println("BLE peer connected");
    // Request a shorter interval; iOS decides the final negotiated parameters.
    server->updateConnParams(info.getConnHandle(),12,24,0,400);
    if (amsClient == nullptr || !amsClient->isConnected()) {
      amsClient = server->getClient(info);
      amsReady = false; commandReady=false; remoteCommand=nullptr; gotCommandList=false; supportedMask=0;
      lastAMSAttempt = 0;
    }
    // Keep advertising so the companion app can discover the GATT bridge,
    // even when the iPhone has already opened the AMS connection.
    NimBLEDevice::getAdvertising()->start();
  }

  void onDisconnect(NimBLEServer* server, NimBLEConnInfo& info, int reason) override {
    Serial.println("BLE peer disconnected; advertising for reconnect");
    if (amsClient == nullptr || !amsClient->isConnected()) {
      amsClient = nullptr;
      amsReady = false; commandReady=false; remoteCommand=nullptr; gotCommandList=false; supportedMask=0;
    }
  }

  void onAuthenticationComplete(NimBLEConnInfo& info) override {
    Serial.println(info.isEncrypted() ? "BLE security OK" : "BLE security not established");
  }
};
PhoneCallbacks phoneCallbacks;

bool subscribeAMS() {
  if (!amsClient || !amsClient->isConnected()) return false;
  Serial.println("Looking for iPhone Apple Media Service...");
  if (!amsClient->secureConnection()) return false;
  NimBLERemoteService* service = amsClient->getService(AMS_SERVICE);
  if (!service) return false;
  NimBLERemoteCharacteristic* update = service->getCharacteristic(AMS_UPDATE);
  if (!update || !update->subscribe(true, onMusicUpdate)) return false;
  uint8_t trackRequest[] = {2, 0, 1, 2, 3};
  uint8_t playerRequest[] = {0, 0, 1};
  if (!update->writeValue(trackRequest, sizeof(trackRequest), true)) return false;
  if (!update->writeValue(playerRequest, sizeof(playerRequest), true)) return false;
  remoteCommand=service->getCharacteristic("9B3C81D8-57B1-4A8A-B8DF-0E56F7CA51C2");
  commandReady=(remoteCommand!=nullptr && remoteCommand->canWrite());
  if(remoteCommand){
    Serial.printf("AMS remote characteristic found; write=%d notify=%d\n",(int)remoteCommand->canWrite(),(int)remoteCommand->canNotify());
    if(remoteCommand->canNotify())Serial.printf("AMS command subscription: %s\n",remoteCommand->subscribe(true,onCommandList)?"OK":"FAILED");
  }else Serial.println("AMS remote characteristic missing");
  Serial.println("AMS subscribed successfully!");
  return true;
}

void setup() {
  Serial.begin(115200);
  delay(1200);
  Serial.println("JC3248 v10 - Inter glyphs, wavy progress, vinyl-only ambient");
  Serial.printf("PSRAM: %u bytes\n", (unsigned)ESP.getPsramSize());
  pinMode(LCD_BL, OUTPUT);
  digitalWrite(LCD_BL, LOW);
  if (!psramFound()) {
    Serial.println("ERROR: PSRAM not enabled. Select OPI PSRAM.");
    while (true) delay(1000);
  }
  if (!tft->begin(32000000)) {
    Serial.println("ERROR: LCD or canvas initialization failed");
    while (true) delay(1000);
  }
  tft->setRotation(SCREEN_ROTATION);
  digitalWrite(LCD_BL, HIGH);
  tft->fillScreen(0); tft->flush();
  decoded=(uint16_t*)ps_malloc(300*300*2);label=(uint16_t*)ps_malloc(L*L*2);
  recordFrame=(uint16_t*)ps_malloc(320*TOP_H*2);
  albumBase=(uint16_t*)ps_malloc(320*480*2);
  oldLabel=(uint16_t*)ps_malloc(L*L*2);oldAlbum=(uint16_t*)ps_malloc(320*480*2);visibleAlbum=(uint16_t*)ps_malloc(320*480*2);themedDeck=(uint16_t*)ps_malloc(320*480*2);
  oldDeck=(uint16_t*)ps_malloc(320*480*2);visibleDeck=(uint16_t*)ps_malloc(320*480*2);
  if(!decoded||!label||!recordFrame||!albumBase||!oldLabel||!oldAlbum||!visibleAlbum||!themedDeck||!oldDeck||!visibleDeck){Serial.println("PSRAM allocation failed");while(true)delay(1000);}
  settingsReady=settings.begin("musicv7",false); // retain existing mode
  if(settingsReady){albumMode=settings.getBool("album",false);brightnessPct=constrain(settings.getUChar("bright",70),10,100);rpmIndex=min((int)settings.getUChar("rpm",1),3);themeIndex=min((int)settings.getUChar("theme",0),4);crossfade=settings.getBool("fade",true);stillView=settings.getBool("still",false);}
  VINYL_RPM=speeds[rpmIndex];backlightPWM=ledcAttach(LCD_BL,5000,8);applyBrightness();
  if(!backlightPWM)Serial.println("Backlight PWM unavailable; full brightness retained");
  clearLabel();
  initCache();
  // No current track at startup: show the default cover until AMS identifies a song.
  showDefaultArtwork();
  fading=false;updateVisibleAlbum(256);updateVisibleDeck(256);
  if(crossfade&&!stillView){memset(oldLabel,0,L*L*2);memset(oldAlbum,0,320*480*2);memcpy(oldDeck,themedDeck,320*480*2);oldAccent=targetAccent;oldPalette=targetPalette;fading=true;fadeStart=millis();updateVisibleAlbum(0);}
  Wire.begin(4,8);Wire.setClock(400000);Wire.setTimeOut(12);
  Wire.beginTransmission(0x3B);Serial.printf("Touch I2C probe: %d (0=OK)\n",Wire.endTransmission());
  Serial.println("LCD initialized; custom fallback artwork ready.");

  metadataMutex = xSemaphoreCreateMutex();
  if (!metadataMutex) { Serial.println("ERROR: metadata mutex allocation"); while (true) delay(1000); }
  commandQueue=xQueueCreate(6,sizeof(uint8_t));
  if(!commandQueue){Serial.println("ERROR: command queue allocation failed");while(true)delay(1000);}
  Serial.println("Serial test keys: p=play/pause, n=next, b=previous, 8/9=8/11-byte touch request, d=raw touch debug toggle");
  NimBLEDevice::init("S3 Music");
  NimBLEDevice::setSecurityAuth(true, false, true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
  NimBLEDevice::setMTU(247);

  NimBLEServer* server = NimBLEDevice::createServer();
  server->setCallbacks(&phoneCallbacks, false);
  server->advertiseOnDisconnect(true);

  NimBLEService* bridge = server->createService(BRIDGE_SERVICE);
  titleCharacteristic = bridge->createCharacteristic(
    TITLE_UUID, NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY, 200);
  artistCharacteristic = bridge->createCharacteristic(
    ARTIST_UUID, NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY, 200);
  NimBLECharacteristic* incomingArt = bridge->createCharacteristic(
    ARTWORK_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR, 512);
  cacheCharacteristic=bridge->createCharacteristic(CACHE_UUID,NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY,9);
  ackCharacteristic=bridge->createCharacteristic(ACK_UUID,NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY,11);
  uint8_t emptyCache[9]={0},emptyAck[11]={0};
  cacheCharacteristic->setValue(emptyCache,sizeof(emptyCache));ackCharacteristic->setValue(emptyAck,sizeof(emptyAck));
  incomingArt->setCallbacks(&artworkCallbacks);
  titleCharacteristic->setValue(" ");
  artistCharacteristic->setValue(" ");
  bridge->start();
  server->start();

  // Reuse the same AMS solicitation advertisement that worked for your iPhone.
  const uint8_t solicitation[] = {
    0x11, 0x15,
    0xDC, 0xF8, 0x55, 0xAD, 0x02, 0xC5, 0xF4, 0x8E,
    0x3A, 0x43, 0x36, 0x0F, 0x2B, 0x50, 0xD3, 0x89
  };
  NimBLEAdvertisementData primary;
  primary.setFlags(0x06);
  primary.setName("S3 Music");
  primary.addData(solicitation, sizeof(solicitation));

  NimBLEAdvertisementData scanResponse;
  scanResponse.addServiceUUID(BRIDGE_SERVICE);

  NimBLEAdvertising* advertising = server->getAdvertising();
  advertising->setAdvertisementData(primary);
  advertising->setScanResponseData(scanResponse);
  advertising->enableScanResponse(true);
  Serial.println(advertising->start() ? "BLE advertising started" : "BLE advertising FAILED");
  Serial.println("Pair S3 Music to your iPhone; then open the iOS artwork app.");
  if(fading)fadeStart=millis();
}

// Native portrait touch coordinates; use these compile-time options if your board is mirrored.
#define TOUCH_SWAP_XY 0
#define TOUCH_MIRROR_X 0
#define TOUCH_MIRROR_Y 0
static bool useLongTouchRequest=true;
static bool rawTouchDebug=false;
void queueCommand(uint8_t c){
 if(!amsReady||!commandReady){Serial.println("COMMAND: AMS remote not ready (pair iPhone and start music)");return;}
 if((c==AMS_SHUFFLE||c==AMS_REPEAT)&&!extraSupported(c))return;
 if(xQueueSend(commandQueue,&c,0)==pdTRUE){feedbackCommand=c;feedbackUntil=millis()+180;Serial.printf("COMMAND queued: %u\n",c);}
 else Serial.println("COMMAND queue full");
}
void pollSerial(){
 while(Serial.available()){
  char c=Serial.read();
  if(c=='p')queueCommand(AMS_TOGGLE);else if(c=='n')queueCommand(AMS_NEXT);else if(c=='b')queueCommand(AMS_PREV);
  else if(c=='8'||c=='9'){useLongTouchRequest=c=='9';Serial.printf("Touch request: %d bytes\n",useLongTouchRequest?11:8);}
  else if(c=='m')toggleMode();
  else if(c=='g'){settingsOpen=!settingsOpen;settingsDirty=true;modeDirty=true;}
  else if(c=='s'){Serial.printf("CACHE: SD=%d SD hits=%lu RAM hits=%lu misses=%lu saves=%lu\n",sdReady,(unsigned long)sdHits,(unsigned long)ramHits,(unsigned long)cacheMisses,(unsigned long)cacheWrites);}
  else if(c=='d'){rawTouchDebug=!rawTouchDebug;Serial.printf("Raw touch debug: %d\n",rawTouchDebug);}
 }
}
void pollTouch(){
 static uint32_t last=0,lastTap=0,lastError=0,lastRaw=0,lastContact=0;
 static bool held=false;static int releases=0;
 uint32_t now=millis();if(now-last<20)return;last=now;
 const uint8_t cmd[11]={0xB5,0xAB,0xA5,0x5A,0,0,0,8,0,0,0};uint8_t d[8]={0};
 Wire.beginTransmission(0x3B);Wire.write(cmd,useLongTouchRequest?11:8);
 int err=Wire.endTransmission();
 if(err){if(now-lastError>2000){lastError=now;Serial.printf("TOUCH I2C write error %d\n",err);}return;}
 delayMicroseconds(50);
 size_t count=Wire.requestFrom((uint8_t)0x3B,(uint8_t)8);
 if(count!=8){if(now-lastError>2000){lastError=now;Serial.printf("TOUCH I2C short read %u\n",(unsigned)count);}return;}
 for(int i=0;i<8;i++)d[i]=Wire.read();
 if(rawTouchDebug&&now-lastRaw>=200){lastRaw=now;Serial.printf("RAW %02X %02X %02X %02X %02X %02X %02X %02X\n",d[0],d[1],d[2],d[3],d[4],d[5],d[6],d[7]);}
 int event=d[2]>>6;
 if(d[1]==0||event==1){if(++releases>=2){held=false;releases=2;}return;}
 if(d[1]>2)return;
 releases=0;
 int rawX=((d[2]&15)<<8)|d[3],rawY=((d[4]&15)<<8)|d[5];int x=rawX,y=rawY;
 if(TOUCH_SWAP_XY){int temp=x;x=y;y=temp;}if(TOUCH_MIRROR_X)x=319-x;if(TOUCH_MIRROR_Y)y=479-y;
 if(SCREEN_ROTATION==2){x=319-x;y=479-y;}
 // A new down event can recover after a missed release; repeated contact cannot repeat a command.
 bool freshDown=event==0&&now-lastContact>180;
 lastContact=now;
 if((held&&!freshDown)||now-lastTap<220)return;
 held=true;lastTap=now;Serial.printf("TOUCH raw=%d,%d mapped=%d,%d event=%d\n",rawX,rawY,x,y,event);
 if(x<0||x>=320||y<0||y>=480)return;
 if(settingsOpen){settingsTap(x,y);return;}
 if(y<35){if(x>=264){settingsOpen=true;settingsDirty=true;}return;}
 if(y>=453){if(x>=54&&x<266){bool wantAlbum=x>=160;if(wantAlbum!=albumMode)toggleMode();}return;}
 if(y<408){Serial.println("TOUCH outside playback controls");return;}
 if(x<45&&extraSupported(AMS_SHUFFLE)){queueCommand(AMS_SHUFFLE);return;}
 if(x>275&&extraSupported(AMS_REPEAT)){queueCommand(AMS_REPEAT);return;}
 queueCommand(x<116?AMS_PREV:x>204?AMS_NEXT:AMS_TOGGLE);
}
void bleWorker(void*){
 for(;;){
  if(amsClient&&amsClient->isConnected()&&!amsReady&&(lastAMSAttempt==0||millis()-lastAMSAttempt>=3000)){lastAMSAttempt=millis();amsReady=subscribeAMS();}
  uint8_t c;
  if(xQueueReceive(commandQueue,&c,0)==pdTRUE){
   if(amsReady&&commandReady&&amsClient&&amsClient->isConnected()&&remoteCommand){
    uint32_t mask=supportedMask;
    if(c==AMS_TOGGLE&&gotCommandList&&!(mask&(1UL<<c))){xSemaphoreTake(metadataMutex,portMAX_DELAY);c=playing?AMS_PAUSE:AMS_PLAY;xSemaphoreGive(metadataMutex);}
    // Some media apps do not publish a command list promptly. A write with response
    // supplies a useful error instead of silently disabling the controls.
    if(gotCommandList&&!(mask&(1UL<<c)))Serial.printf("AMS command %u not advertised; trying write\n",c);
    bool ok=remoteCommand->writeValue(&c,1,true);
    Serial.printf("AMS command %u: %s\n",c,ok?"accepted by iPhone":"WRITE FAILED");
   }else Serial.println("AMS command lost: remote disconnected or not ready");
  }
  vTaskDelay(pdMS_TO_TICKS(15));
 }
}
void loop(){
 static bool started=false;if(!started){started=true;xTaskCreate(bleWorker,"ams",8192,nullptr,1,nullptr);}
 pollTouch();pollSerial();
 xSemaphoreTake(metadataMutex,portMAX_DELAY);
 String title=songTitle,artist=songArtist;bool active=playing&&amsReady;float dur=duration,el=elapsedBase+(millis()-playbackStamp)*0.001f*playbackRate;
 xSemaphoreGive(metadataMutex);if(!isfinite(el)||el<0)el=0;if(!isfinite(dur)||dur<=0)dur=0;if(dur>0)el=min(el,dur);
 bool changed=title!=lastSentTitle||artist!=lastSentArtist;
 if(changed){
  modeDirty=true;
  uint64_t next=trackKey(title,artist);
  if(next!=currentTrackKey){currentTrackKey=next;bool hit=loadCached(next);cacheStatus(hit,next);coverPending=!hit;pendingSince=millis();if(hit&&settingsReady)settings.putULong64("lastArt",next);}

 }
 if(title!=lastSentTitle){lastSentTitle=title;titleCharacteristic->setValue(std::string(title.c_str()));titleCharacteristic->notify();}
 if(artist!=lastSentArtist){lastSentArtist=artist;artistCharacteristic->setValue(std::string(artist.c_str()));artistCharacteristic->notify();}
 size_t n=0;uint64_t key=0;uint16_t token=0;bool fast=false;
 portENTER_CRITICAL(&jpegLock);if(newJpeg){n=stagedLength;key=stagedKey;token=stagedToken;fast=stagedFast;memcpy(displayJpeg,stagedJpeg,n);newJpeg=false;}portEXIT_CRITICAL(&jpegLock);
 if(n){
  bool ok=false;
  if(!fast||key==0||key==currentTrackKey){ok=drawJPEG(displayJpeg,n);if(ok&&fast&&key&&decodedW>=300&&decodedH>=300){rememberRAM(key,displayJpeg,n);cacheStatus(true,key);}}
  else {Serial.println("ART: outdated track; not displaying or caching");}
  if(fast){sendArtAck(ok,key,token);if(ok&&key&&decodedW>=300&&decodedH>=300){rememberSD(key,displayJpeg,n);if(settingsReady)settings.putULong64("lastArt",key);}}
 }
 // No explicit no-match message in the v6 app: use fallback after the existing grace period.
 if(coverPending&&millis()-pendingSince>1200)showDefaultArtwork();
 if(settingsOpen){if(settingsDirty)drawSettings();delay(1);return;}
 static uint32_t frame=0,prev=millis(),lastStats=millis(),marqueeStart=millis();static int frames=0;static bool previous=false,previousReady=false;static int lastSecond=-1;static bool dirty=true;
 static int lastTitleOffset=-1,lastArtistOffset=-1,titleWidth=0,artistWidth=0,lastFeedback=-1,titleScale=240,artistScale=195;
 String displayTitle=title.length()?title:String("Connect iPhone");
 if(coverPending&&!stillView&&crossfade&&shownTitle.length()&&shownTitle!="Connect iPhone"){displayTitle=shownTitle;artist=shownArtist;}
 if(displayTitle!=shownTitle||artist!=shownArtist){oldTitleOffset=max(0,lastTitleOffset);oldArtistOffset=max(0,lastArtistOffset);shownTitle=displayTitle;shownArtist=artist;}
 static String measuredTitle,measuredArtist;
 if(displayTitle!=measuredTitle||artist!=measuredArtist||lastTitleOffset<0){marqueeStart=millis();titleScale=textWidth(displayTitle)>284?220:240;titleWidth=scaledWidth(displayTitle,titleScale);artistWidth=scaledWidth(artist,artistScale,true);measuredTitle=displayTitle;measuredArtist=artist;}
 uint32_t age=millis()-marqueeStart;
 int titleOffset=stillView?0:marqueeOffset(titleWidth,age),artistOffset=stillView?0:marqueeOffset(artistWidth,age);
 bool textDirty=titleOffset!=lastTitleOffset||artistOffset!=lastArtistOffset;
 int currentFeedback=(int32_t)(feedbackUntil-millis())>0?feedbackCommand:-1;
 static uint32_t lastMask=0;uint32_t mask=commandReady?supportedMask:0;
 dirty|=modeDirty||changed||n||active!=previous||amsReady!=previousReady||(int)el!=lastSecond||currentFeedback!=lastFeedback||mask!=lastMask||fading;
 uint32_t now=millis();bool waveDirty=!stillView&&((active&&dur>0)||waveAmplitude>.06f);bool ambientDirty=!albumMode&&!stillView&&active;
 if(now-frame>=33&&(dirty||textDirty||waveDirty||ambientDirty||(!albumMode&&!stillView&&(omega>0.02f||active||arm>0.01f)))){
  float dt=min(0.12f,(now-prev)*0.001f);prev=now;frame=now;
  float target=active&&!stillView?(VINYL_RPM*6.2831853f/60.0f):0.0f;omega+=(target-omega)*min(1.f,dt*6);if(omega<0.02f&&!active)omega=0;
  angle=fmodf(angle+omega*dt,6.2831853f);
  if(!stillView&&active){wavePhase=fmodf(wavePhase+dt*4.2f,6.2831853f);if(!albumMode)ambientPhase=fmodf(ambientPhase+dt*.16f,6.2831853f);}
  waveAmplitude+=( (active&&!stillView?3.6f:0.f)-waveAmplitude)*min(1.f,dt*8.f);if(stillView||waveAmplitude<.06f)waveAmplitude=0;
  // Asset positions run from parked to inward; use the last part of the travel for progress.
  float progress=dur>0?constrain(el/dur,0.f,1.f):0.f;
  float targetArm=active?(0.72f+0.28f*progress):0.f;
  if(stillView){omega=0;arm=targetArm;}else arm+=(targetArm-arm)*min(1.f,dt*5);
  unsigned weight=fadeWeight();if(fading){updateVisibleAlbum(weight);updateVisibleDeck(weight);if(weight>=256){fading=false;updateVisibleAlbum(256);updateVisibleDeck(256);}}
  if(albumMode&&dirty)tft->draw16bitRGBBitmap(0,0,visibleAlbum,320,480);
  pressedButton=currentFeedback==AMS_PREV?86:currentFeedback==AMS_NEXT?234:currentFeedback>=0&&currentFeedback<=AMS_TOGGLE?160:-1;
  if(dirty){
   if(albumMode){
    drawControls(active,commandReady,dur>0?el/dur:0,el,dur);
   }else {vinylRestore(320,160);drawVinylControls(active,commandReady,dur>0?el/dur:0,el,dur);}
   drawExtras();drawModeSelector();

  }
  if(dirty||waveDirty)drawProgress(active,progress,el,dur);
  if(dirty||textDirty){marqueeLine(displayTitle,320,245,titleWidth,titleOffset,titleScale);marqueeLine(artist,350,180,artistWidth,artistOffset,artistScale);lastTitleOffset=titleOffset;lastArtistOffset=artistOffset;}
  if(!albumMode)drawRecord(angle,arm);
  if(!albumMode||dirty)drawHeader();
  tft->flush();lastMask=mask;modeDirty=false;dirty=false;previous=active;previousReady=amsReady;lastSecond=(int)el;lastFeedback=currentFeedback;frames++;
 }
 if(now-lastStats>=5000){Serial.printf("Rendered frames/s (includes idle): %.1f\n",frames*1000.0f/(now-lastStats));frames=0;lastStats=now;}
 delay(1);
}
