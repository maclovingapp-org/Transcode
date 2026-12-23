#!/usr/bin/env swift
// Draws the DMG window background (660×400 @2x): accent gradient, an arrow and "Drag to Applications".
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let version = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""
let size = CGSize(width: 1320, height: 800)
let space = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func p3(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
let colors = [p3(0.97, 0.97, 1.0), p3(0.86, 0.87, 0.99)] as CFArray
let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: 0, y: 0), options: [])
// Arrow between the app (left) and Applications (right) icon positions.
ctx.setStrokeColor(p3(0.37, 0.42, 0.82, 0.9))
ctx.setLineWidth(10)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 560, y: 430)); ctx.addLine(to: CGPoint(x: 760, y: 430)); ctx.strokePath()
ctx.move(to: CGPoint(x: 720, y: 470)); ctx.addLine(to: CGPoint(x: 762, y: 430)); ctx.addLine(to: CGPoint(x: 720, y: 390)); ctx.strokePath()
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
let style = NSMutableParagraphStyle(); style.alignment = .center
let title = NSAttributedString(string: "Drag Transcode to Applications", attributes: [
    .font: NSFont.systemFont(ofSize: 40, weight: .semibold), .foregroundColor: NSColor(white: 0.15, alpha: 1), .paragraphStyle: style])
title.draw(in: CGRect(x: 0, y: 160, width: size.width, height: 60))
let sub = NSAttributedString(string: "Transcode \(version) · built only with Apple's media frameworks", attributes: [
    .font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor(white: 0.4, alpha: 1), .paragraphStyle: style])
sub.draw(in: CGRect(x: 0, y: 110, width: size.width, height: 40))
let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
rep.size = CGSize(width: 660, height: 400)
try rep.representation(using: .png, properties: [:])!.write(to: out)
