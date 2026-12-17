#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
static void mark(const char *c){const char*p=getenv("FORKLOG");if(!p)return;int fd=open(p,O_WRONLY|O_APPEND|O_CREAT,0644);if(fd>=0){write(fd,c,1);close(fd);}}
pid_t fork(void){static pid_t(*r)(void);if(!r)r=dlsym(RTLD_NEXT,"fork");mark("f");return r();}
pid_t vfork(void){static pid_t(*r)(void);if(!r)r=dlsym(RTLD_NEXT,"fork");mark("f");return r();}
int execve(const char*a,char*const b[],char*const c[]){static int(*r)(const char*,char*const[],char*const[]);if(!r)r=dlsym(RTLD_NEXT,"execve");mark("e");return r(a,b,c);}
