# A Sienna based Production Cost Modelling Tool 

This repository contains an open-source Production Cost Modelling (PCM) tool built using the Sienna ecosystem - a suite of Julia packages developed by NREL for standardised, transparent power system modelling.

https://github.com/NREL-Sienna

The project is intended to replicate the University of Sydney’s MAST PCM tool as a case study to explore the Sienna framework as an alternative platform for future grid modelling. It aims to demonstrate Sienna’s modular structure, open-source workflow, and reproducible design principles.

---

## Project Structure

The entire workflow is orchestrated through pipeline.jl, which calls a set of modular helper scripts:

- data_handling.jl - handles system and component data conversion from MAST formats into Sienna-compatible data structures.

- forecasting.jl - generates and attaches deterministic 48-hour renewable and load forecasts.

- plotting.jl - processes simulation outputs, plots generation and cost metrics, and summarises key results.

All model configuration parameters (such as start date, forecast horizon, solver selection, and simulation type) are stored in config.json, enabling full reproducibility and flexible experimentation.

---


## Usage

  ```bash
  julia pipeline.jl
  ```