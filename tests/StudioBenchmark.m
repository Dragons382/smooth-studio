#define main app_main_unused
#include "../AudioLab.m"
#undef main

// Artificial stationary tones, not songs or a perceptual-quality test. The same
// fixture is used in all lanes; RMS adjustment is analysis-only (no peak claim
// is made about rescaled output).
typedef struct { double s,c,ss,cc,amp; int side; } TestTone;
typedef struct { double a[8],b[8],power,kpower,peak,gr; long limited; Svf k[2][2]; } Stats;
static unsigned rng;
static double random01(void){rng=1664525u*rng+1013904223u;return rng/4294967296.;}
static double powerDB(double a,double b){return 10*log10(fmax(a,1e-24)/fmax(b,1e-24));}
static const char *names[]={"classic","studio_generic","studio_mac17_8"};
static const char *categories[]={"upper_vocal","lower_vocal","wide_detail","same_side_mask"};
static const int rateList[]={44100,48000};
static Bus2 benchBus[3];static Engine classic[3];static Tune2 a,b;static _Atomic int vol;

int main(int argc,char **argv){
 rng=argc>1?(unsigned)strtoul(argv[1],NULL,10):20261225u;
 const unsigned seed=rng;
 printf("seed,case,rate,category,engine,ratio_improvement_db,rms_matched_target_db,rms_change_db,k_weighted_change_db,output_peak,limiter_active_pct,mean_limiter_reduction_db\n");
 atomic_store(&bassPct,15);atomic_store(&voicePct,119);atomic_store(&spacePct,114);
 atomic_store(&detailPct,0);atomic_store(&maskPct,0);atomic_store(&bridgePct,100);
 atomic_store(&vol,-250); // tenths of a dB (-25 dB)
 for(int k=0;k<P_N;k++){atomic_store(&a.v[k],knobs[k].start);atomic_store(&b.v[k],knobs[k].start);}
 for(int cat=0;cat<4;cat++)for(int j=0;j<8;j++){
   const int fs=rateList[j&1],warm=6*fs,end=7*fs;
   TestTone t[8]={0}; double ampSum=0;
   for(int k=0;k<8;k++){
     int lo,hi;
     if(k<2){
       if(cat==0){lo=3000+500*k;hi=lo+450;}
       else if(cat==1){lo=1100+500*k;hi=lo+450;}
       else{lo=1600+1800*k;hi=lo+850;t[k].side=1;}
     }else{
       const int ranges[6][2]={{65,105},{190,270},{300,390},{450,600},{800,990},{5100,6500}};
       lo=ranges[k-2][0];hi=ranges[k-2][1];t[k].side=cat==3||(cat==2&&k==7);
     }
     int hz=lo+(int)((hi-lo)*random01());
     double ph=2*M_PI*random01(),omega=2*M_PI*hz/fs;
     t[k].s=sin(ph);t[k].c=cos(ph);t[k].ss=sin(omega);t[k].cc=cos(omega);
     t[k].amp=(k<2?.025:.04)*(.6+1.8*random01())*(j%4==0?.45:j%4==1?.75:1.);
     if(k>=2&&k<=4&&j%3==0)t[k].amp*=1.9;
     ampSum+=t[k].amp;
   }
   double scale=fmin(1.,.83/ampSum);
   Stats st[4]={0}; // index 0 is raw unprocessed input; others are actual playback bus
   for(int n=0;n<4;n++)for(int c=0;c<2;c++)kInit(st[n].k[c],fs);
   for(int n=0;n<3;n++){
     atomic_store(&speakerFit,n==2);
     setupDSP(&classic[n],fs,8);
     memset(&benchBus[n],0,sizeof benchBus[n]);
     atomic_store(&benchBus[n].active,n==0?SLOT_CLASSIC:SLOT_A);
     atomic_store(&benchBus[n].matched,1);
     busInit(&benchBus[n],fs,&a,&b,&vol,classicForTest,&classic[n]);
   }
   atomic_store(&speakerFit,0);
   for(int i=0;i<end;i++){
     double m=0,s=0,L[4],R[4];
     for(int k=0;k<8;k++){
       double z=t[k].s*t[k].amp*scale;if(t[k].side)s+=z;else m+=z;
     }
     L[0]=m+s;R[0]=m-s;
     for(int n=0;n<3;n++){
       busRender(&benchBus[n],L[0],R[0],&L[n+1],&R[n+1]);
       if(!isfinite(L[n+1])||!isfinite(R[n+1])||fabs(L[n+1])>.9701||fabs(R[n+1])>.9701){
         fprintf(stderr,"FAIL nonfinite or peak ceiling: case %d/%d engine %d\n",cat,j,n);return 1;
       }
     }
     for(int n=0;n<4;n++){
       double l= L[n],r=R[n];
       st[n].peak=fmax(st[n].peak,fmax(fabs(l),fabs(r)));
       double u=svf(&st[n].k[0][1],svf(&st[n].k[0][0],l)),v=svf(&st[n].k[1][1],svf(&st[n].k[1][0],r));
       if(i>=warm){
         double mid=.5*(l+r),side=.5*(l-r);
         st[n].power+=mid*mid+side*side;st[n].kpower+=u*u+v*v;
         for(int k=0;k<8;k++){double y=t[k].side?side:mid;st[n].a[k]+=y*t[k].s;st[n].b[k]+=y*t[k].c;}
         if(n){double g=benchBus[n-1].lane[n==1?SLOT_CLASSIC:SLOT_A].lim.gain;if(n==1)g*=classic[n-1].limiter;
           st[n].limited+=(g<.9999);st[n].gr+=-20*log10(fmax(g,1e-12));}
       }
     }
     for(int k=0;k<8;k++){double z=t[k].s*t[k].cc+t[k].c*t[k].ss;t[k].c=t[k].c*t[k].cc-t[k].s*t[k].ss;t[k].s=z;}
   }
   double tgt[4]={0},mask[4]={0};
   for(int n=0;n<4;n++)for(int k=0;k<8;k++){
     double v=2*hypot(st[n].a[k],st[n].b[k])/fs;
     if(k<2)tgt[n]+=v*v;else mask[n]+=v*v;
   }
   for(int n=1;n<4;n++){
     double rms=powerDB(st[n].power,st[0].power);
     printf("%u,%d,%d,%s,%s,%+.5f,%+.5f,%+.5f,%+.5f,%.6f,%.4f,%.5f\n",seed,j,fs,categories[cat],names[n-1],
       powerDB(tgt[n]/mask[n],tgt[0]/mask[0]),powerDB(tgt[n],tgt[0])-rms,rms,powerDB(st[n].kpower,st[0].kpower),st[n].peak,
       100.*st[n].limited/fs,st[n].gr/fs);
   }
 }
 return 0;
}
