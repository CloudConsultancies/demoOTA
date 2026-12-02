module github.com/CloudConsultancies/demoOTA/app

// The Go of Yocto scarthgap (1.22.x) builds the app for the image, so the
// code may use only what Go 1.22 has. CI tests with this version too.
go 1.22
