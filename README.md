# Production Cost Modelling Tool (Under Development)

This project is an under-development Production Cost Modelling (PCM) Tool using the Sienna ecosystem – a suite of Julia packages developed by NREL to standardize and open-source power systems modelling.

The objective is to meet and exceed the functionality of the existing MAST PCM tool developed by the University of Sydney, with improved modularity and flexibility for future applications.

---

## Project Structure

### Data Handling
- `modelling.jl` (with the help of `data_handling.jl`):  
  Converts existing data structures from MAST to Sienna-compatible formats.

### Forecasting
- `forecasting.jl`:  
  Adds time series data for renewable traces and loads.  
  Loads can be added in both normalised or scaled formats.

### Simulation
- `PCM.jl`:  
  - Loads a system from the `/output_systems` directory  
  - Builds a Unit Commitment (UC) problem based on specifications in the config file  
  - Builds, solves, and saves the results in the `simulation_results` folder.

### Plotting
- `plotting.jl`:  
  - Reads the simulation specified by `sim_output_name` in the config file  
  - Generates plots and prints the cost to the terminal.

---

## Configuration

All parameters, such as start date, horizon lengths, solver name, and simulation type, are loaded from a `config.json` file. This allows easy adjustment of settings without modifying the core code.

---

## Usage

```bash
make  # Runs the full pipeline based on the configured settings
